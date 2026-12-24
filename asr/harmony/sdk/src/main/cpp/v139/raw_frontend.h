#pragma once
#include "mobile_core.h"
#include "kaldi-native-fbank/csrc/online-feature.h"
#include <array>
#include <complex>

// PCM-only experimental frontend. It never reads target labels, reference
// activities, cached embeddings, or transcript files during recognition.
namespace v139raw {
using v139::Tensor;using v139::Model;
// ERes2Net downsamples time by eight before variance pooling. At least
// two pooled observations require nine 25ms/10ms fbank frames (105ms PCM).
inline constexpr size_t kIdentityMinSamples=400+8*160;
inline Tensor Fbank(const std::vector<float>& audio,bool speaker) {
  v139::Mark("fbank","begin",{static_cast<int64_t>(audio.size()),speaker?1:0});knf::FbankOptions opts;opts.frame_opts.dither=0;opts.frame_opts.snip_edges=speaker;
  opts.frame_opts.window_type=speaker?"hamming":"povey";
  opts.mel_opts.num_bins=80;opts.mel_opts.low_freq=20;opts.mel_opts.high_freq=speaker?0:-400;
  opts.use_log_fbank=false;opts.use_energy=false;
  knf::OnlineFbank fb(opts);std::vector<float> input=audio;
  if(speaker)for(auto& x:input)x*=32768.f;
  fb.AcceptWaveform(16000,input.data(),input.size());fb.InputFinished();
  int64_t frames=fb.NumFramesReady();v139::Mark("fbank","frames",{frames});if(frames<1)throw std::runtime_error("audio too short for fbank");Tensor out({1,frames,80});
  // Lhotse's energy_floor config controls its energy feature; log-mel itself
  // clamps to float32 epsilon, just like torchaudio/kaldi.
  for(int64_t f=0;f<frames;++f){auto row=fb.GetFrame(f);for(int m=0;m<80;++m)out.data[f*80+m]=std::log(std::max(row[m],std::numeric_limits<float>::epsilon()));}
  if(speaker)for(int m=0;m<80;++m){float mean=0;for(int64_t f=0;f<frames;++f)mean+=out.data[f*80+m];mean/=frames;for(int64_t f=0;f<frames;++f)out.data[f*80+m]-=mean;}
  return out;
}
inline void Normalize(std::vector<float>& v){double sum=0;for(auto x:v)sum+=x*x;float norm=std::sqrt(sum)+1e-8f;for(auto& x:v)x/=norm;}
struct Prepared {Tensor fbank,activity,registration;double prepare_ms=0;Prepared(Tensor f,Tensor a,Tensor r):fbank(std::move(f)),activity(std::move(a)),registration(std::move(r)){} };
class IncrementalFrontend;
class RawFrontend {
  friend class IncrementalFrontend;
  friend struct StreamingTestAccess;
  Ort::Env env{ORT_LOGGING_LEVEL_WARNING,"v137"};Ort::SessionOptions opts;
  std::unique_ptr<Model> pre,enc,head,state,identity;
  Tensor bank,window,silence;
  static constexpr int block=32,capacity=188;
  Tensor Mel(const std::vector<float>& audio,int64_t origin=0,int64_t requested=-1){
    int64_t frames=requested<0?audio.size()/160:requested;Tensor out({1,128,frames});
    std::array<std::complex<double>,512> a;std::array<double,257> power;std::array<int,512> reverse;
    std::array<std::complex<double>,256> twiddle;double pi=std::acos(-1.0);
    for(int i=0;i<512;++i){int r=0;for(int b=0;b<9;++b)r|=((i>>b)&1)<<(8-b);reverse[i]=r;}
    for(int i=0;i<256;++i)twiddle[i]=std::polar(1.,-2*pi*i/512);
    for(int64_t f=0;f<frames;++f){
      for(int n=0;n<512;++n){int64_t t=origin+f*160-256+n;double value=0;
        if(t>=0 && t<static_cast<int64_t>(audio.size()))value=static_cast<double>(audio[t])-(t?0.97*audio[t-1]:0.);
        double win=n>=56&&n<456?window.data[n-56]:0.;a[reverse[n]]={value*win,0};}
      for(int size=2;size<=512;size*=2)for(int i=0;i<512;i+=size)for(int j=0;j<size/2;++j){auto v=a[i+j+size/2]*twiddle[j*(512/size)];auto u=a[i+j];a[i+j]=u+v;a[i+j+size/2]=u-v;}
      for(int k=0;k<257;++k)power[k]=std::norm(a[k]);
      for(int m=0;m<128;++m){double value=0;for(int k=0;k<257;++k)value+=bank.data[m*257+k]*power[k];out.data[m*frames+f]=std::log(value+std::pow(2.,-24));}
    }
    return out;
  }
public:
  std::vector<float> Embed(const std::vector<float>& wave){if(wave.size()<kIdentityMinSamples)throw std::runtime_error("identity PCM needs at least 9 fbank frames");auto f=Fbank(wave,true);std::vector<Ort::Value> values;values.push_back(f.Value());auto r=identity->Run({"fbank"},values,{"embedding"});auto t=Tensor::Copy(r[0]);if(t.data.size()!=256||!std::all_of(t.data.begin(),t.data.end(),[](float x){return std::isfinite(x);}))throw std::runtime_error("invalid speaker identity embedding");Normalize(t.data);if(!std::all_of(t.data.begin(),t.data.end(),[](float x){return std::isfinite(x);}))throw std::runtime_error("invalid normalized identity embedding");return t.data;}
  Tensor Pre(Tensor& mel,int64_t offset,int64_t frames){
    Tensor x({1,128,frames});auto source=mel.shape[2];
    for(int m=0;m<128;++m)for(int64_t f=0;f<frames;++f)if(offset+f<source)x.data[m*frames+f]=mel.data[m*source+offset+f];
    std::vector<Ort::Value> values;values.push_back(x.Value());return Tensor::Copy(pre->Run({"mel"},values,{"feats"})[0]);
  }
public:
  RawFrontend(const std::string& model_dir,int threads=4):bank(Tensor::Read(model_dir+"/sortformer/melbank.bin")),window(Tensor::Read(model_dir+"/sortformer/window.bin")),silence(Tensor::Read(model_dir+"/sortformer/silence.bin")) {
    opts.SetIntraOpNumThreads(threads);opts.SetInterOpNumThreads(1);if(std::ifstream(model_dir+"/bounded-memory.flag").good()){opts.DisableCpuMemArena();opts.DisableMemPattern();/* Keep packed weights across streaming blocks. */}opts.AddConfigEntry("session.intra_op.allow_spinning","0");
    pre.reset(new Model(env,model_dir+"/sortformer/pre_encode.onnx",opts));enc.reset(new Model(env,model_dir+"/sortformer/encoder_layers.onnx",opts));head.reset(new Model(env,model_dir+"/sortformer/speaker_head.onnx",opts));state.reset(new Model(env,model_dir+"/sortformer/spkcache_update.onnx",opts));identity.reset(new Model(env,model_dir+"/identity.onnx",opts));
  }
  Prepared Prepare(const std::vector<float>& wave,const std::vector<float>& enrollment) {
    if(wave.size()<1600 || enrollment.size()<400)throw std::runtime_error("insufficient 16 kHz mono PCM");
    v139::Mark("prepare","begin",{static_cast<int64_t>(wave.size()),static_cast<int64_t>(enrollment.size())});auto started=std::chrono::steady_clock::now();auto fb=Fbank(wave,false);int64_t n=(fb.shape[1]-7)/2-3;
    if(n<1)throw std::runtime_error("mixture too short for ASR");
    std::vector<float> reg(enrollment.begin(),enrollment.begin()+std::min<size_t>(80000,enrollment.size()));
    auto enr=Embed(reg);auto mel=Mel(wave);int64_t mel_frames=mel.shape[2];Tensor cues({1,mel_frames,4});
    Tensor scache({1,188,512}),spreds({1,188,4}),fifo({1,188,512});int64_t sc=0,fl=0,compressed=0;
    std::array<std::vector<float>,4> proto;std::array<double,4> weights{};
    auto memory=Ort::MemoryInfo::CreateCpu(OrtArenaAllocator,OrtMemTypeDefault);int64_t one=1;
    for(int64_t pos=0;pos<mel_frames;pos+=block*8){
      auto chunk=Pre(mel,pos,block*8);int64_t rc_frames=std::min<int64_t>(8,mel_frames-pos-block*8);Tensor rc({1,0,512});if(rc_frames>=8)rc=Pre(mel,pos+block*8,rc_frames);
      int64_t count=sc+fl+block+rc.shape[1];Tensor context({1,count,512});auto cursor=context.data.begin();cursor=std::copy_n(scache.data.begin(),sc*512,cursor);cursor=std::copy_n(fifo.data.begin(),fl*512,cursor);cursor=std::copy(chunk.data.begin(),chunk.data.end(),cursor);std::copy(rc.data.begin(),rc.data.end(),cursor);
      std::vector<Ort::Value> ev;ev.push_back(context.Value());auto encoded=enc->Run({"feats"},ev,{"enc"});std::vector<Ort::Value> hv;hv.push_back(std::move(encoded[0]));auto full=head->Run({"enc"},hv,{"probs"});const auto probs=full[0].GetTensorData<float>();
      Tensor means({1,count,4});for(int64_t i=0;i<count;++i)for(int k=0;k<4;++k){float sum=0;for(int j=0;j<8;++j)sum+=probs[(i*8+j)*4+k];means.data[i*4+k]=sum/8;}
      Tensor chunk_pad({1,124,512}),chunk_preds({1,124,4}),fifo_new({1,188,4}),cache_new({1,188,4});
      std::copy(chunk.data.begin(),chunk.data.end(),chunk_pad.data.begin());std::copy_n(means.data.begin()+(sc+fl)*4,block*4,chunk_preds.data.begin());std::copy_n(means.data.begin()+sc*4,fl*4,fifo_new.data.begin());std::copy_n(means.data.begin(),sc*4,cache_new.data.begin());
      int64_t chunk_len=block;std::vector<Ort::Value> sv;
      sv.push_back(scache.Value());sv.push_back(spreds.Value());sv.push_back(Ort::Value::CreateTensor<int64_t>(memory,&sc,1,&one,1));sv.push_back(fifo.Value());sv.push_back(Ort::Value::CreateTensor<int64_t>(memory,&fl,1,&one,1));sv.push_back(Ort::Value::CreateTensor<int64_t>(memory,&compressed,1,&one,1));sv.push_back(chunk_pad.Value());sv.push_back(chunk_preds.Value());sv.push_back(Ort::Value::CreateTensor<int64_t>(memory,&chunk_len,1,&one,1));sv.push_back(fifo_new.Value());sv.push_back(cache_new.Value());sv.push_back(silence.Value());
      auto updated=state->Run({"spkcache","spkcache_preds","sc_len","fifo","f_len","compressed","chunk","chunk_preds","chunk_len","fifo_preds_new","cache_preds_new","sil_emb"},sv,{"spkcache_out","spkcache_preds_out","sc_len_out","fifo_out","f_len_out","compressed_out"});
      // Read probability rows before state lengths change.
      const float* current=probs+(sc+fl)*8*4;
      for(int k=0;k<4;++k){std::vector<float> solo;for(int j=0;j<block*8;++j){int active=0;for(int s=0;s<4;++s)active+=current[j*4+s]>.5f;if(active!=1 || current[j*4+k]<=.5f)continue;int64_t begin=(pos+j)*160,end=std::min<int64_t>(begin+160,wave.size());if(begin<end)solo.insert(solo.end(),wave.begin()+begin,wave.begin()+end);}
        if(solo.size()<12800)continue;auto embedding=Embed(solo);double weight=solo.size()/16000.;if(weights[k]==0)proto[k]=embedding;else{for(int d=0;d<256;++d)proto[k][d]=proto[k][d]*weights[k]+embedding[d]*weight;Normalize(proto[k]);}weights[k]+=weight;}
      int best=-1;float confidence=-2;
      for(int k=0;k<4;++k)if(weights[k]>0){float sim=0;for(int d=0;d<256;++d)sim+=proto[k][d]*enr[d];if(sim>confidence){confidence=sim;best=k;}}
      if(best>=0)for(int j=0;j<block*8 && pos+j<mel_frames;++j){float target=current[j*4+best],other=0;for(int k=0;k<4;++k)if(k!=best)other=std::max(other,current[j*4+k]);int64_t ix=(pos+j)*4;cues.data[ix]=target;cues.data[ix+1]=other;cues.data[ix+2]=std::min(target,other);cues.data[ix+3]=std::max(confidence,0.f);}
      scache=Tensor::Copy(updated[0]);spreds=Tensor::Copy(updated[1]);sc=updated[2].GetTensorData<int64_t>()[0];fifo=Tensor::Copy(updated[3]);fl=updated[4].GetTensorData<int64_t>()[0];compressed=updated[5].GetTensorData<int64_t>()[0];
    }
    Tensor activity({1,n,4});for(int64_t t=0;t<n;++t){int64_t idx=std::max<int64_t>(0,std::min<int64_t>(mel_frames-1,static_cast<int64_t>((.0425+t*.02)/.01)));std::copy_n(cues.data.begin()+idx*4,4,activity.data.begin()+t*4);}
    Prepared result(std::move(fb),std::move(activity),Fbank(reg,true));result.prepare_ms=v139::Ms(started);return result;
  }
};
} // namespace v137
