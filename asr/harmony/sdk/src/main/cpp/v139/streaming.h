#pragma once
#include <future>
#ifndef V95_DIAR_BLOCK
#define V95_DIAR_BLOCK 32
#endif
#include "raw_frontend.h"
#include "hotwords.h"
#include "target_endpoint.h"
#include <deque>
#include <functional>

namespace v139raw {
struct ActivityFrame { double time; float target,other,overlap,identitySimilarity; int targetSlot=-1; };
struct SlotFrame { double time; std::array<float,4> probabilities; };
// The working PCM/mel/fbank queues are bounded independently of session length.
class IncrementalFrontend {
  RawFrontend& raw;
  bool identityEnabled=true;
  static constexpr int block=V95_DIAR_BLOCK;
  v139::Tensor scache{{1,188,512}},spreds{{1,188,4}},fifo{{1,188,512}};
  int64_t sc=0,fl=0,compressed=0,total=0,base=0,next=0;
  std::array<std::vector<float>,4> proto;
  std::array<double,4> weights{};

  std::vector<float> enr,pcm;
public:
  v139::Tensor registration;
  std::deque<std::array<float,4>> cues;
  int64_t cueBase=0;
  std::vector<ActivityFrame> activity;
  std::vector<SlotFrame> slotActivity;
  const std::vector<float>& Enrollment() const {return enr;}
  IncrementalFrontend(RawFrontend& r,const std::vector<float>& enrollment,bool computeIdentity=true,const std::vector<float>* cached=nullptr):raw(r),identityEnabled(computeIdentity),registration({1,0,80}) {
    if(enrollment.size()<400)throw std::runtime_error("registration needs at least 400 samples");
    std::vector<float> reg(enrollment.begin(),enrollment.begin()+std::min<size_t>(960000,enrollment.size()));
    if(identityEnabled)enr=cached?*cached:raw.Embed(reg);
  }
  void Accept(const float* data,size_t n,bool final,int64_t drainTo=0) {
    pcm.insert(pcm.end(),data,data+n);total+=n;
    const int64_t melTotal=total/160;
    while(next<melTotal) {
      // Only consume complete 80 ms strides. Keep live lookahead and the slot cache.
      int64_t block=V95_DIAR_BLOCK;
      if(!final && next*160+(block*8+8)*160+256>total){
        if(next*160>=drainTo || total<drainTo+1536) break;
        block=std::min<int64_t>(block,(total-next*160-1536)/1280);
        if(block<1)break;
      }
      int64_t origin=next*160-base;
      auto mel=raw.Mel(pcm,origin,std::min<int64_t>(block*8+8,melTotal-next));
      int64_t mel_frames=mel.shape[2],pos=0;
      Tensor cues({1,mel_frames,4});
      std::vector<float> wave(pcm.begin()+origin,pcm.end());
      auto memory=Ort::MemoryInfo::CreateCpu(OrtArenaAllocator,OrtMemTypeDefault);int64_t one=1;
      auto chunk=raw.Pre(mel,pos,block*8);int64_t rc_frames=std::min<int64_t>(8,mel_frames-pos-block*8);Tensor rc({1,0,512});if(rc_frames>=8)rc=raw.Pre(mel,pos+block*8,rc_frames);
      int64_t count=sc+fl+block+rc.shape[1];Tensor context({1,count,512});auto cursor=context.data.begin();cursor=std::copy_n(scache.data.begin(),sc*512,cursor);cursor=std::copy_n(fifo.data.begin(),fl*512,cursor);cursor=std::copy(chunk.data.begin(),chunk.data.end(),cursor);std::copy(rc.data.begin(),rc.data.end(),cursor);
      std::vector<Ort::Value> ev;ev.push_back(context.Value());auto encoded=raw.enc->Run({"feats"},ev,{"enc"});std::vector<Ort::Value> hv;hv.push_back(std::move(encoded[0]));auto full=raw.head->Run({"enc"},hv,{"probs"});const auto probs=full[0].GetTensorData<float>();
      Tensor means({1,count,4});for(int64_t i=0;i<count;++i)for(int k=0;k<4;++k){float sum=0;for(int j=0;j<8;++j)sum+=probs[(i*8+j)*4+k];means.data[i*4+k]=sum/8;}
      Tensor chunk_pad({1,124,512}),chunk_preds({1,124,4}),fifo_new({1,188,4}),cache_new({1,188,4});
      std::copy(chunk.data.begin(),chunk.data.end(),chunk_pad.data.begin());std::copy_n(means.data.begin()+(sc+fl)*4,block*4,chunk_preds.data.begin());std::copy_n(means.data.begin()+sc*4,fl*4,fifo_new.data.begin());std::copy_n(means.data.begin(),sc*4,cache_new.data.begin());
      int64_t chunk_len=block;std::vector<Ort::Value> sv;
      sv.push_back(scache.Value());sv.push_back(spreds.Value());sv.push_back(Ort::Value::CreateTensor<int64_t>(memory,&sc,1,&one,1));sv.push_back(fifo.Value());sv.push_back(Ort::Value::CreateTensor<int64_t>(memory,&fl,1,&one,1));sv.push_back(Ort::Value::CreateTensor<int64_t>(memory,&compressed,1,&one,1));sv.push_back(chunk_pad.Value());sv.push_back(chunk_preds.Value());sv.push_back(Ort::Value::CreateTensor<int64_t>(memory,&chunk_len,1,&one,1));sv.push_back(fifo_new.Value());sv.push_back(cache_new.Value());sv.push_back(raw.silence.Value());
      auto updated=raw.state->Run({"spkcache","spkcache_preds","sc_len","fifo","f_len","compressed","chunk","chunk_preds","chunk_len","fifo_preds_new","cache_preds_new","sil_emb"},sv,{"spkcache_out","spkcache_preds_out","sc_len_out","fifo_out","f_len_out","compressed_out"});
      // Read probability rows before state lengths change.
      const float* current=probs+(sc+fl)*8*4;
      if(identityEnabled)for(int k=0;k<4;++k){std::vector<float> solo;for(int j=0;j<block*8;++j){int active=0;for(int s=0;s<4;++s)active+=current[j*4+s]>.5f;if(active!=1 || current[j*4+k]<=.5f)continue;int64_t begin=j*160,end=std::min<int64_t>(begin+160,wave.size());if(begin<end)solo.insert(solo.end(),wave.begin()+begin,wave.begin()+end);}
        // V155 uses only the current block for each solo observation.
        if(solo.size()<12800)continue;auto embedding=raw.Embed(solo);double weight=solo.size()/16000.;if(weights[k]==0)proto[k]=embedding;else{for(int d=0;d<256;++d)proto[k][d]=proto[k][d]*weights[k]+embedding[d]*weight;Normalize(proto[k]);}weights[k]+=weight;}
      int best=-1;float confidence=-2;
      for(int k=0;k<4;++k)if(weights[k]>0){float sim=0;for(int d=0;d<256;++d)sim+=proto[k][d]*enr[d];if(sim>confidence){confidence=sim;best=k;}}
      if(best>=0)for(int j=0;j<block*8 && pos+j<mel_frames;++j){float target=current[j*4+best],other=0;for(int k=0;k<4;++k)if(k!=best)other=std::max(other,current[j*4+k]);int64_t ix=(pos+j)*4;cues.data[ix]=target;cues.data[ix+1]=other;cues.data[ix+2]=std::min(target,other);cues.data[ix+3]=std::max(confidence,0.f);}
      scache=Tensor::Copy(updated[0]);spreds=Tensor::Copy(updated[1]);sc=updated[2].GetTensorData<int64_t>()[0];fifo=Tensor::Copy(updated[3]);fl=updated[4].GetTensorData<int64_t>()[0];compressed=updated[5].GetTensorData<int64_t>()[0];
      for(int j=0;j<std::min<int64_t>(block*8,mel_frames);++j) {
        std::array<float,4> a;std::copy_n(cues.data.begin()+j*4,4,a.begin());
        this->cues.push_back(a);
        SlotFrame slot;slot.time=(next+j)*.01;std::copy_n(current+j*4,4,slot.probabilities.begin());slotActivity.push_back(slot);
        activity.push_back({(next+j)*.01,a[0],a[1],a[2],best>=0?confidence:std::numeric_limits<float>::quiet_NaN(),best});
      }
      next+=block*8;
      int64_t discard=std::max<int64_t>(0,std::min<int64_t>(total,next*160-320)-base);
      pcm.erase(pcm.begin(),pcm.begin()+discard);base+=discard;
    }
  }
  int64_t CueEnd()const{return cueBase+cues.size();}
  void DiscardCues(int64_t before) {while(!cues.empty()&&cueBase<before){cues.pop_front();++cueBase;}}
  size_t BufferedSamples()const{return pcm.size();}
};
} // namespace v139raw

#include "verify.h"
namespace v139 {
struct Endpoint {
  int64_t startSample=0,endSample=0,speechEndSample=0;
  size_t tokenStart=0,tokenEnd=0;
  std::string ownerStatus="short";
  std::string reason;
  std::string text;std::vector<int64_t> tokens;std::vector<std::string> tokenTexts;std::vector<double> timestamps;
};
struct StreamingResult : Result {
  std::vector<double> timestamps;
  std::vector<std::string> tokenTexts;
  std::vector<v139raw::ActivityFrame> activity;
  std::vector<Endpoint> endpoints;
  std::string previewText,pendingText;size_t pendingTokenStart=0;
  size_t hotwordCount=0,hotwordUnknownRows=0;
  bool isFinal=false,isLast=false;
  int64_t acceptedSamples=0,processedFrames=0,speechObservedThroughSample=0;
  size_t bufferedSamples=0,bufferedFbankFrames=0,bufferedCueFrames=0,bufferedEncoderChunks=0;
};
struct PartialSnapshot {size_t pendingTokenStart=0,stableTokenCount=0;int64_t acceptedSamples=0;std::string pendingText;std::vector<std::string> tokenTexts;std::vector<double> timestamps;};
class IncrementalEngine {
  friend struct HotwordTestAccess;
  std::function<void(const PartialSnapshot&)> partialObserver;
  size_t acceptTokenStart=0;
  void ObservePartial();
  phone::Runtime& e;
 public:
  bool sharedPreview=false;
 private:
  int64_t embedOffset=0,previewProcessed=0,previewCut=0;
  std::deque<Tensor> acoustic;
  std::vector<Tensor> previewStates;
  int lastCtc=0;
  std::deque<std::pair<int64_t,int>> previewTokens;
  using Tokens=std::vector<std::pair<int64_t,int>>;
  std::future<Tokens> pendingPreview;
  Tensor previewEc{{1,128,3,19}};
  int64_t previewOffset=0;
  bool firstPreviewSeen=false;
  Tokens draft;
  void CollectPreview(bool wait){
    if(!pendingPreview.valid())return;
    if(!wait && pendingPreview.wait_for(std::chrono::seconds(0))!=std::future_status::ready)return;
    auto updates=pendingPreview.get();
    for(auto item:updates){
      if(item.second<0){item.second=-item.second;draft={item};continue;}
      firstPreviewSeen=true;draft.clear();previewTokens.push_back(item);
    }
  }
  Tokens DecodePreview(Tensor& block,int start,bool tryEarly){
    Tokens emitted;
    Tensor following({1,32,256});
    int64_t valid=0,one=1;
    auto mem=Ort::MemoryInfo::CreateCpu(OrtArenaAllocator,OrtMemTypeDefault);
    std::vector<Ort::Value> v;v.push_back(block.Value());v.push_back(following.Value());
    v.push_back(Ort::Value::CreateTensor<int64_t>(mem,&previewProcessed,1,&one,1));v.push_back(Ort::Value::CreateTensor<int64_t>(mem,&valid,1,&one,1));for(auto& s:previewStates)v.push_back(s.Value());
    std::vector<const char*> ins,outs;for(auto& s:names)ins.push_back(s.c_str());for(auto& s:outputs)outs.push_back(s.c_str());
    auto out=e.encoder->Run(ins,v,outs);auto shape=out[0].GetTensorTypeAndShapeInfo().GetShape();

    if(shape.at(2)!=768||shape.at(1)!=8||out[2].GetTensorData<int64_t>()[0]!=previewProcessed+16)
      throw std::runtime_error("Invalid 320 ms preview state");
    constexpr int frames=8;
    auto project=[&](const float *A){
      const float *B=A+768*16;
      Tensor projected({frames,768});
      for(int i=0;i<frames;i++){
        float *x=projected.data.data()+768*i,mid[16]={};
        std::copy_n(out[0].GetTensorData<float>()+768*i,768,x);
        for(int j=0;j<768;j++)for(int k=0;k<16;k++)mid[k]+=x[j]*A[16*j+k];
        for(int k=0;k<16;k++)for(int j=0;j<768;j++)x[j]+=mid[k]*B[k*768+j];
      }
      std::vector<Ort::Value> inputs;inputs.push_back(projected.Value());
      auto logits=e.ctc->Run({"x"},inputs,{"y"});
      if(logits[0].GetTensorTypeAndShapeInfo().GetElementCount()!=frames*8000)throw std::runtime_error("Bad CTC head");
      return Tensor::Copy(logits[0]);
    };
    auto scores=project(e.previewAB.data());
    for(int t=0;t<frames;++t){
      auto row=scores.data.data()+t*8000;
      int id=std::max_element(row,row+8000)-row;
      if(id>2&&id!=lastCtc)emitted.emplace_back(start+t,id);
      lastCtc=id;
    }
    // Temporary first token only. Normal CTC always replaces it.
    if(tryEarly&&emitted.empty()){
      auto early=project(e.previewAB.data()+2*768*16);
      float best=-1.f;int label=0,time=0;
      for(int t=0;t<frames;++t){
        auto row=early.data.data()+t*8000;
        auto p=std::max_element(row+3,row+8000);
        float score=*p-*std::max_element(row,row+3);
        if(score>best){best=score;label=p-row;time=start+t;}
      }
      if(label)emitted.emplace_back(time,-label);
    }
    previewProcessed=out[2].GetTensorData<int64_t>()[0];
    for(size_t i=0;i<previewStates.size();i++)previewStates[i]=Tensor::Copy(out[i+3]);
    return emitted;
  }
  v139raw::IncrementalFrontend raw;
  // Silero runs on the same audio clock as the target tracker.
  Tensor vadPcm{{1,512}},vadH{{2,1,64}},vadC{{2,1,64}};
  int vadFill=0,voiced=0;
  int64_t vadClock=0,voiceEnd=0,quietCut=0;
  bool armed=false;
  void ObserveRoom(const float* data,size_t n){
    if(!targetEndpoints || endpointSilenceSeconds<=0)return;
    for(size_t i=0;i<n;++i){
      vadPcm.data[vadFill++]=data[i];
      if(vadFill<512)continue;
      vadFill=0;vadClock+=512;
      std::vector<Ort::Value> in;
      in.push_back(vadPcm.Value());in.push_back(vadH.Value());in.push_back(vadC.Value());
      auto y=e.vad->Run({"x","h","c"},in,{"prob","new_h","new_c"});
      vadH=Tensor::Copy(y[1]);vadC=Tensor::Copy(y[2]);
      float p=y[0].GetTensorData<float>()[0];
      if(p>=(armed?.35f:.5f)){
        if(++voiced>=3)armed=true;
        voiceEnd=vadClock;
      }else{
        voiced=0;
        if(armed && vadClock-voiceEnd>=std::llround(endpointSilenceSeconds*16000)){
          armed=false;
          if(voiceEnd>utteranceStart)quietCut=voiceEnd;
        }
      }
    }
  }
  phone::Memory local;
  phone::Verify verify;
  phone::TargetTurnGuard turnGuard;
  // Suppressed outputs must not change beam length normalization downstream.
  size_t excludedTokens=0;
  size_t searchLength() const { return committed.size()+excludedTokens; }
  phone::Floats audio,encoded,biases;
  phone::Slice observations;
  int64_t frameBase=0,melBase=0;
  void CheckOwner(Endpoint& ep);
  std::unique_ptr<knf::OnlineFbank> fbank;
  Tensor voice{{1,0}},ec{{1,128,3,19}},fc{{1,256,24}};
  std::deque<Tensor> conditioned;
  std::vector<Tensor> states;
  std::vector<std::string> names,outputs;
  int64_t samples=0,fbOffset=0,popped=0,processed=0,encoderPosition=0;
  std::map<std::vector<int64_t>,double> hyps;
  std::map<std::vector<int64_t>,std::vector<double>> times;
  std::unique_ptr<sherpa_onnx::ContextGraph> contextGraph;
  std::map<std::vector<int64_t>,const sherpa_onnx::ContextState*> contextStates;
  uint64_t hotwordCandidateSteps=0,hotwordBeamFrames=0;
  std::vector<int64_t> committed;
  std::vector<double> committedTimes;
  bool finished=false,inSpeech=false,targetEndpoints=false;
  TargetEndpointTracker targetEndpoint;
  TargetEndpointAssist assist;
  double speechStart=0,lastSpeech=0,endpointSilenceSeconds=.8;
  StreamingResult result;
  struct PendingEndpoint : Endpoint {int64_t silenceThroughSample=0;};
  std::deque<PendingEndpoint> pendingEndpoints;
  size_t finalizedTokens=0;int64_t utteranceStart=0,decodedThroughSample=0,maxUtteranceSamples=320000;
  std::function<void(const Endpoint&)> endpointObserver;
  void PublishEndpoints(bool final);
  void Beam(const float* data,const float* bias,int64_t len,int64_t dim);
  void Encode(bool final,int64_t validFrames);
  bool CanDrainSilenceEndpoint()const;
public:
  IncrementalEngine(phone::Runtime& engine,v139raw::RawFrontend& frontend,const std::vector<float>& enrollment,double endpointSilenceMs=800,int64_t utteranceSamples=320000,const HotwordConfig& hotwords={},bool targetEndpointMode=false,const phone::Enrollment* cached=nullptr):e(engine),raw(frontend,enrollment,true,cached?&cached->identity:nullptr),local(cached?cached->local:e.local.prepare(frontend,enrollment,raw.Enrollment())),verify(e,enrollment,cached),targetEndpoints(targetEndpointMode) {
    if(!std::isfinite(endpointSilenceMs)||endpointSilenceMs<0)throw std::runtime_error("endpointSilenceMs must be finite and nonnegative");endpointSilenceSeconds=endpointSilenceMs/1000.;
    if(utteranceSamples<160)throw std::runtime_error("maxUtteranceSamples must be at least 160");maxUtteranceSamples=utteranceSamples;
    if(!e.streaming)throw std::runtime_error("incremental API requires encoder-stream.onnx");
    knf::FbankOptions o;o.frame_opts.dither=0;o.frame_opts.snip_edges=false;o.frame_opts.window_type="povey";
    o.mel_opts.num_bins=80;o.mel_opts.low_freq=20;o.mel_opts.high_freq=-400;o.use_log_fbank=false;o.use_energy=false;
    fbank=std::make_unique<knf::OnlineFbank>(o);
    voice=Tensor({1,256});voice.data=raw.Enrollment();
    Ort::AllocatorWithDefaultOptions a;
    for(size_t i=0;i<e.encoder->session.GetInputCount();++i){auto n=e.encoder->session.GetInputNameAllocated(i,a);names.emplace_back(n.get());if(i>=4)states.emplace_back(e.encoder->session.GetInputTypeInfo(i).GetTensorTypeAndShapeInfo().GetShape());}
    for(size_t i=0;i<e.encoder->session.GetOutputCount();++i){auto n=e.encoder->session.GetOutputNameAllocated(i,a);outputs.emplace_back(n.get());}
    contextGraph=MakeHotwordGraph(hotwords,&result.hotwordCount,&result.hotwordUnknownRows);
    hyps[{-1,e.blank}]=0;times[{-1,e.blank}]={};if(contextGraph)contextStates[{-1,e.blank}]=contextGraph->Root();
  }
  ~IncrementalEngine(){if(pendingPreview.valid())pendingPreview.wait();}
  void SetEndpointObserver(std::function<void(const Endpoint&)> observer){endpointObserver=std::move(observer);}
  void SetPartialObserver(std::function<void(const PartialSnapshot&)> observer){partialObserver=std::move(observer);}
  phone::Enrollment::Bytes ExportEnrollment(const phone::Floats& pcm)const {
    return phone::Enrollment{raw.Enrollment(),verify.e,verify.center,verify.refs,local,verify.em,verify.es}.encode(pcm);
  }
  size_t HotwordCount()const{return result.hotwordCount;}
  size_t HotwordUnknownRows()const{return result.hotwordUnknownRows;}
  StreamingResult Accept(const std::vector<float>& pcm,bool final) {
    if(finished)throw std::runtime_error("stream already finalized");
    if(!std::all_of(pcm.begin(),pcm.end(),[](float x){return std::isfinite(x);}))throw std::runtime_error("nonfinite PCM");
    acceptTokenStart=finalizedTokens;result.activity.clear();result.endpoints.clear();
    // Slice callers' arbitrary-sized writes before entering feature extraction.
    for(size_t p=0;p<pcm.size() || (final&&p==pcm.size());) {
      size_t n=std::min<size_t>(1600,pcm.size()-p);bool last=final&&p+n==pcm.size();
      const float* data=n?pcm.data()+p:nullptr;
      if(n){audio.insert(audio.end(),data,data+n);fbank->AcceptWaveform(16000,data,n);samples+=n;}
      if(last)fbank->InputFinished();
      ObserveRoom(data,n);
      // Keep up to 480 ms of observed silence for delayed RNN-T emissions.
      const int64_t cut=quietCut?((quietCut+std::min<int64_t>(7680,vadClock-quietCut)+639)/640)*640:0;
      int64_t need=cut;
      if(!pendingEndpoints.empty())need=std::max(need,pendingEndpoints.front().endSample);
      const int64_t drain=need?((need+10239)/10240)*10240+1280:0;
      raw.Accept(n?data:dummy,n,last,drain);
      for(size_t j=0;j<raw.slotActivity.size();++j){
        observations.cues.push_back(raw.cues.at(raw.cues.size()-raw.slotActivity.size()+j));
        observations.slotActivity.push_back(raw.slotActivity[j]);
      }
      raw.slotActivity.clear();
      auto markQuiet=[&](int64_t through){
        if(targetEndpoints && quietCut && through>=cut){
          if(quietCut>utteranceStart && cut<=samples){
            PendingEndpoint ep;ep.startSample=utteranceStart;ep.endSample=std::max<int64_t>(cut,decodedThroughSample);
            ep.speechEndSample=quietCut;ep.reason="room-silence";
            pendingEndpoints.push_back(ep);if(endpointObserver)endpointObserver(ep);
            utteranceStart=ep.endSample;targetEndpoint=TargetEndpointTracker{};inSpeech=false;lastSpeech=cut/16000.;
          }
          quietCut=0;
        }
      };
      if(raw.activity.empty()){markQuiet(raw.CueEnd()*160);PublishEndpoints(false);}
      for(auto a:raw.activity){result.activity.push_back(a);
        // Sortformer posterior is acoustic speech evidence. Silence duration is
        // measured on its 10 ms timeline, never inferred from decoder blanks.
        const bool speech=std::max(a.target,a.other)>.5f;
        const int64_t frameStart=std::llround(a.time*16000);
        // Extend only the original contiguous silence. A later speaker or a
        // short interjection must permanently stop this endpoint's evidence.
        if(!speech)for(auto& ep:pendingEndpoints)if(ep.reason=="silence"&&ep.silenceThroughSample==frameStart)ep.silenceThroughSample=frameStart+160;
        bool ended=false;
        markQuiet(frameStart+160);
        if(targetEndpoints) {
          assist.Push(frameStart+160,a.target,a.other,a.identitySimilarity,a.targetSlot);
          ended=targetEndpoint.Observe(frameStart,a.target,a.targetSlot,a.identitySimilarity,std::llround(endpointSilenceSeconds*16000));
          inSpeech=targetEndpoint.active;lastSpeech=targetEndpoint.speechEnd/16000.;
        } else {
          if(speech){if(!inSpeech){speechStart=a.time;inSpeech=true;}lastSpeech=a.time+.01;}
          else ended=inSpeech&&endpointSilenceSeconds>0&&a.time+.01-lastSpeech>=endpointSilenceSeconds;
        }
        if(ended){PendingEndpoint ep;ep.startSample=utteranceStart;ep.endSample=std::min<int64_t>(samples,std::llround((a.time+.01)*16000));ep.speechEndSample=std::llround(lastSpeech*16000);ep.silenceThroughSample=ep.endSample;ep.reason=targetEndpoints?"target-silence":"silence";pendingEndpoints.push_back(ep);if(endpointObserver)endpointObserver(ep);utteranceStart=ep.endSample;inSpeech=false;}
        int64_t through=std::min<int64_t>(samples,std::llround((a.time+.01)*16000));
        if(through-utteranceStart>=maxUtteranceSamples){PendingEndpoint ep;ep.startSample=utteranceStart;ep.endSample=through;ep.speechEndSample=std::max<int64_t>(ep.startSample,std::llround(lastSpeech*16000));ep.reason="max-duration";pendingEndpoints.push_back(ep);if(endpointObserver)endpointObserver(ep);utteranceStart=through;}
      }
      if(quietCut && quietCut<=utteranceStart)quietCut=0;
      result.speechObservedThroughSample=std::min<int64_t>(samples,raw.CueEnd()*160);raw.activity.clear();
      if(last&&endpointObserver){Endpoint ep;ep.startSample=utteranceStart;ep.endSample=samples;ep.speechEndSample=std::max<int64_t>(ep.startSample,std::llround(lastSpeech*16000));ep.reason="finish";endpointObserver(ep);}
      int64_t frames=fbank->NumFramesReady();
      int64_t valid=(frames-7)/2-3;
      // Independent preview subsampling and KV state, 32 new mel frames per step.
      while(sharedPreview&&!last&&previewOffset+45<=frames){
        CollectPreview(true);
        if(previewStates.empty())previewStates=states;
        Tensor x({1,45,80});
        for(int i=0;i<45;i++){
          auto row=fbank->GetFrame(previewOffset+i);
          for(int j=0;j<80;j++)x.data[80*i+j]=std::log(std::max(row[j],std::numeric_limits<float>::epsilon()));
        }
        pendingPreview=std::async(std::launch::async,[this,x=std::move(x),start=previewOffset/4,early=!firstPreviewSeen&&draft.empty()]()mutable{
          std::vector<Ort::Value> v;v.push_back(x.Value());v.push_back(previewEc.Value());
          auto out=e.embed->Run({"x","embed_cache"},v,{"/out_norm/Mul_1_output_0","next_embed_cache"});
          auto block=Tensor::Copy(out[0]);previewEc=Tensor::Copy(out[1]);
          return DecodePreview(block,start,early);
        });
        previewOffset+=32;
      }
      // Cache each unconditioned block once, ahead of diarization.
      while(embedOffset<frames && (last || (embedOffset+77<=frames && embedOffset/2+32<=valid))) {
        Tensor x({1,77,80});
        for(int64_t i=0;i<std::min<int64_t>(77,frames-embedOffset);++i){auto row=fbank->GetFrame(embedOffset+i);for(int m=0;m<80;++m)x.data[i*80+m]=std::log(std::max(row[m],std::numeric_limits<float>::epsilon()));}
        std::vector<Ort::Value> v;v.push_back(x.Value());v.push_back(ec.Value());
        auto out=e.embed->Run({"x","embed_cache"},v,{"/out_norm/Mul_1_output_0","next_embed_cache"});
        acoustic.push_back(Tensor::Copy(out[0]));ec=Tensor::Copy(out[1]);

        embedOffset+=64;
      }
      while(!acoustic.empty() && (last || fbOffset+66<raw.CueEnd())) {
        Tensor a({1,32,4});
        for(int i=0;i<32&&fbOffset/2+i<valid;++i){int64_t ix=4+fbOffset+2*i;ix=std::min<int64_t>(ix,raw.CueEnd()-1);if(ix>=raw.cueBase&&ix<raw.CueEnd())std::copy(raw.cues[ix-raw.cueBase].begin(),raw.cues[ix-raw.cueBase].end(),a.data.begin()+i*4);}
        std::vector<Ort::Value> v;v.push_back(acoustic.front().Value());v.push_back(voice.Value());v.push_back(a.Value());v.push_back(fc.Value());
        auto out=e.front->Run({"/out_norm/Mul_1_output_0","voice","activity","film_cache"},v,{"conditioned","next_film_cache"});
        conditioned.push_back(Tensor::Copy(out[0]));e.local.apply(local,conditioned.back(),a);
        fc=Tensor::Copy(out[1]);acoustic.pop_front();fbOffset+=64;
        int64_t discard=std::min(fbOffset,frames)-popped;if(discard>0){fbank->Pop(discard);popped+=discard;}
        raw.DiscardCues(fbOffset+4);
        Encode(false,valid);
      }
      if(!last&&CanDrainSilenceEndpoint())Encode(true,valid);
      if(last){Encode(true,std::max<int64_t>(0,valid));PublishEndpoints(true);finished=true;break;}
      p+=n;if(p==pcm.size())break;
    }
    for(auto& h:hyps)if(h.first.size()>4096)throw std::runtime_error("unresolved beam exceeds 4096 tokens; closeStream required");
    auto best=std::max_element(hyps.begin(),hyps.end(),[this](auto&a,auto&b){return a.second/(searchLength()+a.first.size())<b.second/(searchLength()+b.first.size());});
    result.tokens=committed;result.tokens.insert(result.tokens.end(),best->first.begin()+2,best->first.end());
    result.timestamps=committedTimes;auto& ts=times.at(best->first);result.timestamps.insert(result.timestamps.end(),ts.begin(),ts.end());
    result.text.clear();result.tokenTexts.clear();for(auto t:result.tokens){result.text+=e.pieces.at(t);result.tokenTexts.push_back(e.pieces.at(t));}
    result.pendingTokenStart=finalizedTokens;result.pendingText.clear();for(size_t i=finalizedTokens;i<result.tokens.size();++i)result.pendingText+=e.pieces.at(result.tokens[i]);
    CollectPreview(final);
    result.previewText.clear();
    if(sharedPreview&&!final){
      for(const auto& ep:result.endpoints)previewCut=std::max<int64_t>(previewCut,ep.endSample);
      while(!previewTokens.empty()&&previewTokens.front().first*640<previewCut)
        previewTokens.pop_front();
      for(const auto& item:previewTokens)result.previewText+=e.pieces.at(item.second);
      if(!firstPreviewSeen)for(const auto& item:draft)if(item.first*640>=previewCut)result.previewText+=e.pieces.at(item.second);
    }
    result.isLast=final;result.isFinal=final||!result.endpoints.empty();result.acceptedSamples=samples;result.processedFrames=encoderPosition;result.bufferedSamples=raw.BufferedSamples();result.bufferedFbankFrames=fbank->NumFramesReady()-popped;result.bufferedCueFrames=raw.cues.size();result.bufferedEncoderChunks=conditioned.size();return result;
  }
private:
  inline static const float dummy[1]={0};
};
inline bool IncrementalEngine::CanDrainSilenceEndpoint()const {
  if(conditioned.size()!=1||pendingEndpoints.empty())return false;
  const auto& ep=pendingEndpoints.front();
  // A confirmed target endpoint can fall inside the last fully conditioned
  // chunk even when another speaker continues. Drain with next_valid=0;
  // preserve real frames and caches. Never cut into a resumed target turn.
  if (ep.reason == "target-silence") {
    const int64_t begin = encoderPosition * 320;
    const int64_t end = begin + 32 * 320;
    return targetEndpoints && !targetEndpoint.active &&
           targetEndpoint.speechEnd == ep.speechEndSample &&
           begin < ep.endSample && ep.endSample <= end;
  }
  // Keep the full diarization block and real conditioned audio. Only the
  // encoder's optional next-block preview may be omitted, and only when both
  // the current chunk and the entire preview are already observed silence.
  return ep.reason=="silence"&&encoderPosition*320>=ep.speechEndSample
    &&(encoderPosition+32)*320>=ep.endSample
    &&(encoderPosition+64)*320<=ep.silenceThroughSample;
}
inline void IncrementalEngine::Encode(bool final,int64_t n) {
  while(!conditioned.empty()) {
    Tensor following({1,32,256});if(conditioned.size()>=2)following=conditioned[1];
    int64_t valid=std::max<int64_t>(0,std::min<int64_t>(32,n-encoderPosition-32)),one=1;
    // next_valid=0 selects the exported encoder's causal output. It keeps the
    // same streaming caches and does not finish/reset the public session.
    if(conditioned.size()<2)valid=0;
    auto mem=Ort::MemoryInfo::CreateCpu(OrtArenaAllocator,OrtMemTypeDefault);
    std::vector<Ort::Value> v;v.push_back(conditioned.front().Value());v.push_back(following.Value());
    v.push_back(Ort::Value::CreateTensor<int64_t>(mem,&processed,1,&one,1));v.push_back(Ort::Value::CreateTensor<int64_t>(mem,&valid,1,&one,1));for(auto& s:states)v.push_back(s.Value());
    std::vector<const char*> ins,outs;for(auto& s:names)ins.push_back(s.c_str());for(auto& s:outputs)outs.push_back(s.c_str());
    auto out=e.encoder->Run(ins,v,outs);auto shape=out[0].GetTensorTypeAndShapeInfo().GetShape();
    int64_t count=std::max<int64_t>(0,std::min<int64_t>(shape[1],(n+1)/2-encoderPosition/2));
    Beam(out[0].GetTensorData<float>(),out[1].GetTensorData<float>(),count,shape[2]);
    processed=out[2].GetTensorData<int64_t>()[0];for(size_t i=0;i<states.size();++i)states[i]=Tensor::Copy(out[i+3]);
    conditioned.pop_front();encoderPosition+=32;ObservePartial();
  }
}
inline void IncrementalEngine::ObservePartial(){
  if(!partialObserver||finalizedTokens!=acceptTokenStart||hyps.empty())return;
  auto best=std::max_element(hyps.begin(),hyps.end(),[this](auto&a,auto&b){return a.second/(searchLength()+a.first.size())<b.second/(searchLength()+b.first.size());});
  const auto& path=best->first;if(path.size()<=2)return;
  size_t common=path.size();for(const auto& h:hyps){common=std::min(common,h.first.size());size_t i=2;while(i<common&&path[i]==h.first[i])++i;common=i;}
  PartialSnapshot out;out.pendingTokenStart=finalizedTokens;out.acceptedSamples=samples;out.stableTokenCount=common>2?common-2:0;
  out.timestamps=times.at(path);for(size_t i=2;i<path.size();++i){out.tokenTexts.push_back(e.pieces.at(path[i]));out.pendingText+=e.pieces.at(path[i]);}
  partialObserver(out);
}
inline void IncrementalEngine::CheckOwner(Endpoint& ep) {
  const auto n=std::clamp<int64_t>(ep.endSample-ep.startSample,0,audio.size());
  const auto m=std::clamp<int64_t>(ep.endSample/160-melBase,0,observations.cues.size());
  int keep=0;
  if(n>=4800 && m && !biases.empty()){
    phone::Path cand;
    for(size_t i=finalizedTokens;i<committed.size();++i){
      cand.history.push_back(committed[i]);
      cand.times.push_back(std::clamp<int64_t>(std::llround(committedTimes[i]*25)-frameBase,0,biases.size()-1));
    }
    bool retry=e.text(cand).empty();
    if(retry){
      phone::Beam again(e);
      again.add(encoded.data(),biases.data(),biases.size(),0,2.25f);
      cand=again.best();
    }
    // Apply the same gate to regular and retry hypotheses. Keep zero on rejection.
    if(e.text(cand).empty()){
      ep.ownerStatus="no-candidate";
    }else{
      phone::Slice slice;
      slice.cues.assign(observations.cues.begin(),observations.cues.begin()+m);
      slice.slotActivity.assign(observations.slotActivity.begin(),observations.slotActivity.begin()+m);
      phone::Evidence evidence(e,cand,encoded,biases,slice);
      // Only dual preview is speculative. Never rewrite a stable prefix.
      auto* guard=sharedPreview && !partialObserver ? &turnGuard : nullptr;
      auto decision=verify.apply(phone::Floats(audio.begin(),audio.begin()+n),cand,retry,evidence,guard);
      keep=decision.kept;ep.ownerStatus=keep?"accepted":"joint";
      if(retry){
        committed.resize(finalizedTokens);committedTimes.resize(finalizedTokens);
        for(int j=0;j<keep;j++){
          committed.push_back(cand.history.at(j+2));
          committedTimes.push_back((frameBase+cand.times.at(j))*.04);
        }
      }
      if (!decision.excluded.empty()) {
        const auto removed=phone::TargetTurnGuard::compact(decision.excluded,finalizedTokens,committed,committedTimes);
        keep-=static_cast<int>(removed);
        excludedTokens+=removed;
        if (!keep) ep.ownerStatus="speaker-mismatch";
      }
    }
  }
  committed.resize(finalizedTokens+keep);committedTimes.resize(finalizedTokens+keep);
  frameBase+=biases.size();encoded.clear();biases.clear();
  audio.erase(audio.begin(),audio.begin()+n);melBase+=m;
  observations.cues.erase(observations.cues.begin(),observations.cues.begin()+m);
  observations.slotActivity.erase(observations.slotActivity.begin(),observations.slotActivity.begin()+m);
}

inline void IncrementalEngine::PublishEndpoints(bool final) {
  if(final){PendingEndpoint ep;ep.startSample=utteranceStart;ep.endSample=samples;ep.speechEndSample=std::max<int64_t>(ep.startSample,std::llround(lastSpeech*16000));ep.reason="finish";pendingEndpoints.push_back(ep);}
  while(!pendingEndpoints.empty() && (final || decodedThroughSample>=pendingEndpoints.front().endSample)) {
    auto ep=pendingEndpoints.front();pendingEndpoints.pop_front();
    if(targetEndpoints)assist.Reset(ep.endSample);
    if(contextGraph&&ep.reason!="max-duration"){
      // Match sherpa's offline modified beam finalize: refund unfinished prefix
      // credit for every hypothesis before selection. Rule3 continuous seams
      // preserve the context state, just like its online CommitRule3Segment.
      for(auto& h:hyps){auto ended=contextGraph->Finalize(contextStates.at(h.first));h.second+=ended.first;contextStates[h.first]=ended.second;}
    }
    auto best=std::max_element(hyps.begin(),hyps.end(),[this](auto&a,auto&b){return a.second/(searchLength()+a.first.size())<b.second/(searchLength()+b.first.size());});
    auto path=best->first;double score=best->second;auto ts=times.at(path);
    const auto* contextState=contextGraph?contextStates.at(path):nullptr;
    // Freeze the chosen prefix at the decoded acoustic endpoint, preserving the
    // predictor's last two real symbols and all acoustic streaming caches.
    committed.insert(committed.end(),path.begin()+2,path.end());committedTimes.insert(committedTimes.end(),ts.begin(),ts.end());
    std::vector<int64_t> history(path.end()-2,path.end());hyps.clear();times.clear();hyps[history]=score;times[history]={};if(contextGraph){contextStates.clear();contextStates[history]=contextState;}
    CheckOwner(ep);
    ep.tokenStart=finalizedTokens;ep.tokenEnd=committed.size();
    for(size_t i=finalizedTokens;i<committed.size();++i){auto t=committed[i];ep.tokens.push_back(t);ep.tokenTexts.push_back(e.pieces.at(t));ep.timestamps.push_back(committedTimes[i]);ep.text+=e.pieces.at(t);}
    finalizedTokens=committed.size();result.endpoints.push_back(std::move(ep));
  }
}
inline void IncrementalEngine::Beam(const float* data,const float* bias,int64_t len,int64_t dim) {
  const int context=e.context,blank=e.blank,unk=e.unk;
  auto mem=Ort::MemoryInfo::CreateCpu(OrtArenaAllocator,OrtMemTypeDefault);
    for(int64_t t=0;t<len;++t){
      std::vector<std::vector<int64_t>> paths;std::vector<double> scores;std::vector<int64_t> history;
      for(auto& p:hyps){paths.push_back(p.first);scores.push_back(p.second);history.insert(history.end(),p.first.end()-context,p.first.end());}
      int64_t batch=paths.size();int64_t hdims[]={batch,context};std::vector<Ort::Value> dv;dv.push_back(Ort::Value::CreateTensor<int64_t>(mem,history.data(),history.size(),hdims,2));auto dec=e.decoder->Run({"history"},dv,{"decoder_out"});
      Tensor enc({batch,dim});for(int64_t b=0;b<batch;++b)std::copy_n(data+t*dim,dim,enc.data.begin()+b*dim);
      std::vector<Ort::Value> jv;jv.push_back(enc.Value());jv.push_back(std::move(dec[0]));auto joined=e.joiner->Run({"encoder","decoder"},jv,{"logits"});auto js=joined[0].GetTensorTypeAndShapeInfo().GetShape();int64_t vocab=js[1];float* logits=joined[0].GetTensorMutableData<float>();
      std::vector<std::pair<double,int64_t>> top;
      for(int64_t b=0;b<batch;++b){auto row=logits+b*vocab;row[blank]+=bias[t];float max=*std::max_element(row,row+vocab);float sum=0;for(int64_t k=0;k<vocab;++k)sum+=std::exp(row[k]-max);float norm=std::log(sum);
        for(int64_t k=0;k<vocab;++k){double score=(row[k]-max-norm)+scores[b];if(top.size()<4 || score>top.back().first){top.push_back({score,b*vocab+k});std::sort(top.begin(),top.end(),[](auto&a,auto&b){return a.first>b.first;});if(top.size()>4)top.pop_back();}}
      }
      // Match sherpa online modified beam search: choose acoustic+old-score
      // top-k first, then advance the graph only for selected nonblank tokens.
      auto oldTimes=times;auto oldContextStates=contextStates;
      times.clear();hyps.clear();if(contextGraph){contextStates.clear();++hotwordBeamFrames;}
      for(auto p:top){
        const auto& source=paths[p.second/vocab];auto path=source;auto token=p.second%vocab;
        const sherpa_onnx::ContextState* nextState=nullptr;
        if(contextGraph){
          nextState=oldContextStates.at(source);
          if(token!=blank&&token!=unk){auto step=contextGraph->ForwardOneStep(nextState,token,false);p.first+=std::get<0>(step);nextState=std::get<1>(step);++hotwordCandidateSteps;}
        }
        if(token!=blank&&token!=unk)path.push_back(token);
        auto it=hyps.find(path);
        if(it==hyps.end()){
          hyps[path]=p.first;times[path]=oldTimes.at(source);
          if(contextGraph)contextStates[path]=nextState;
          if(token!=blank&&token!=unk)times[path].push_back((encoderPosition/2+t)*.04);
        }else{
          double m=std::max(it->second,p.first);it->second=m+std::log(std::exp(it->second-m)+std::exp(p.first-m));
        }
      }
      encoded.insert(encoded.end(),data+t*dim,data+(t+1)*dim);
      biases.push_back(bias[t]);
      decodedThroughSample=(encoderPosition/2+t+1)*640;
      if(targetEndpoints && pendingEndpoints.empty() && decodedThroughSample<=samples) {
        auto top=std::max_element(hyps.begin(),hyps.end(),[this](const auto& a,const auto& b){
          return a.second/(searchLength()+a.first.size())<b.second/(searchLength()+b.first.size());
        });
        std::vector<int64_t> text(committed.begin()+finalizedTokens,committed.end());
        text.insert(text.end(),top->first.begin()+2,top->first.end());
        const char* reason=assist.Check(decodedThroughSample,text,std::llround(endpointSilenceSeconds*16000));
        if(reason) {
          PendingEndpoint ep;
          ep.startSample=utteranceStart;ep.endSample=decodedThroughSample;
          ep.speechEndSample=std::clamp(assist.SpeechEnd(),utteranceStart,decodedThroughSample);
          ep.reason=reason;pendingEndpoints.push_back(ep);
          if(endpointObserver)endpointObserver(ep);
          utteranceStart=ep.endSample;
          // Preserve any new turn already observed beyond the decoder clock.
          if(targetEndpoint.speechEnd<=decodedThroughSample){targetEndpoint.active=false;inSpeech=false;}
        }
      }
      PublishEndpoints(false);
    }
  // Commit only the common beam prefix; retain decoder history and preserve
  // the original length normalization using searchLength().
  size_t common=hyps.begin()->first.size();auto first=hyps.begin()->first;
  for(auto& h:hyps){size_t i=2;while(i<common&&i<h.first.size()&&first[i]==h.first[i]&&times.at(first)[i-2]==times.at(h.first)[i-2])++i;common=i;}
  if(common>2){size_t cut=common-2;auto ts=times.at(first);
    committed.insert(committed.end(),first.begin()+2,first.begin()+common);
    committedTimes.insert(committedTimes.end(),ts.begin(),ts.begin()+cut);
    std::map<std::vector<int64_t>,double> next;decltype(times) nt;decltype(contextStates) nc;
    for(auto& h:hyps){std::vector<int64_t> path(h.first.begin()+cut,h.first.end());next[path]=h.second;auto t=times.at(h.first);t.erase(t.begin(),t.begin()+cut);nt[path]=std::move(t);if(contextGraph)nc[path]=contextStates.at(h.first);}hyps=std::move(next);times=std::move(nt);if(contextGraph)contextStates=std::move(nc);
  }
}
} // namespace v139
