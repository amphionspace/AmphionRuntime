#pragma once
#include "onnxruntime_cxx_api.h"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <fstream>
#ifdef _WIN32
#include <locale>
#include <codecvt>
#endif
#include <map>
#include <memory>
#include <numeric>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

namespace v139 {
struct Tensor {
  std::vector<int64_t> shape;
  std::vector<float> data;
  explicit Tensor(std::vector<int64_t> dims):shape(std::move(dims)) {
    size_t n=1; for(auto d:shape) { if(d<0) throw std::runtime_error("negative dimension"); n*=d; } data.resize(n);
  }
  static Tensor Read(const std::string& path) {
    std::ifstream f(path,std::ios::binary); char magic[4]; uint32_t ndim=0;
    f.read(magic,4); f.read(reinterpret_cast<char*>(&ndim),4);
    if(!f || std::string(magic,4)!="TSF1" || ndim>8) throw std::runtime_error("invalid tensor: "+path);
    std::vector<int64_t> dims(ndim); f.read(reinterpret_cast<char*>(dims.data()),ndim*8); Tensor out(dims);
    f.read(reinterpret_cast<char*>(out.data.data()),out.data.size()*4); if(!f) throw std::runtime_error("truncated tensor: "+path); return out;
  }
  Ort::Value Value() { auto mem=Ort::MemoryInfo::CreateCpu(OrtArenaAllocator,OrtMemTypeDefault);return Ort::Value::CreateTensor<float>(mem,data.data(),data.size(),shape.data(),shape.size()); }
  static Tensor Copy(const Ort::Value& v) {Tensor t(v.GetTensorTypeAndShapeInfo().GetShape());std::copy_n(v.GetTensorData<float>(),t.data.size(),t.data.begin());return t;}
};
inline double Ms(std::chrono::steady_clock::time_point t) {return std::chrono::duration<double,std::milli>(std::chrono::steady_clock::now()-t).count();}
inline thread_local std::string trace_path;
inline void Mark(const std::string& name,const std::string& event,const std::vector<int64_t>& shape={}) {
  if(trace_path.empty())return;long rss=0;std::ifstream status("/proc/self/status");std::string line;
  while(std::getline(status,line))if(line.rfind("VmRSS:",0)==0){std::istringstream v(line.substr(6));v>>rss;break;}
  std::ofstream f(trace_path,std::ios::app);f<<std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count()<<'\t'<<name<<'\t'<<event<<'\t'<<rss<<'\t';for(auto n:shape)f<<n<<',';f<<'\n';
}
inline thread_local std::map<std::string,double> stage_ms;
inline std::basic_string<ORTCHAR_T> ModelPath(const std::string& path) {
#ifdef _WIN32
  return std::wstring_convert<std::codecvt_utf8_utf16<wchar_t>>{}.from_bytes(path);
#else
  return path;
#endif
}
struct Model {
  std::string tag;
  Ort::Session session;
  Model(Ort::Env& env,const std::string& path,Ort::SessionOptions& opts):session(env,ModelPath(path).c_str(),opts),tag(path.substr(path.find_last_of('/')+1)) {}
  std::vector<Ort::Value> Run(std::vector<const char*> ins,std::vector<Ort::Value>& values,std::vector<const char*> outs) {Mark(tag,"begin",values.empty()?std::vector<int64_t>{}:values[0].GetTensorTypeAndShapeInfo().GetShape());auto begin=std::chrono::steady_clock::now();auto result=session.Run(Ort::RunOptions{nullptr},ins.data(),values.data(),values.size(),outs.data(),outs.size());stage_ms[tag]+=Ms(begin);Mark(tag,"end");return result;}
};
struct Result {std::vector<int64_t> tokens;std::string text;double load_ms=0,frontend_ms=0,encoder_ms=0,beam_ms=0;};
class IncrementalEngine;
class Engine {
  friend class IncrementalEngine;
  Ort::Env env{ORT_LOGGING_LEVEL_WARNING,"v136"};
  Ort::SessionOptions opts;
  std::unique_ptr<Model> frontend,encoder,decoder,joiner,registration;
  int blank=0,unk=0,context=2;
  bool streaming=false;
  std::map<int,std::string> pieces;

  std::vector<Ort::Value> Stream(Tensor& h,int64_t n) {
    Ort::AllocatorWithDefaultOptions allocator;
    auto mem=Ort::MemoryInfo::CreateCpu(OrtArenaAllocator,OrtMemTypeDefault);
    std::vector<std::string> names,outputs;std::vector<Tensor> states;
    for(size_t i=0;i<encoder->session.GetInputCount();++i) {
      auto name=encoder->session.GetInputNameAllocated(i,allocator);names.emplace_back(name.get());
      if(i>=4)states.emplace_back(encoder->session.GetInputTypeInfo(i).GetTensorTypeAndShapeInfo().GetShape());
    }
    for(size_t i=0;i<encoder->session.GetOutputCount();++i){auto name=encoder->session.GetOutputNameAllocated(i,allocator);outputs.emplace_back(name.get());}
    std::vector<const char*> ins,outs;for(auto& v:names)ins.push_back(v.c_str());for(auto& v:outputs)outs.push_back(v.c_str());
    std::vector<float> encoded,bias;int64_t processed=0,one=1,dim=0;
    for(int64_t p=0;p<h.shape[1];p+=32) {
      Tensor current({1,32,256}),following({1,32,256});
      std::copy_n(h.data.begin()+p*256,32*256,current.data.begin());
      if(p+32<h.shape[1])std::copy_n(h.data.begin()+(p+32)*256,32*256,following.data.begin());
      int64_t valid=std::max<int64_t>(0,std::min<int64_t>(32,n-p-32));
      std::vector<Ort::Value> values;values.push_back(current.Value());values.push_back(following.Value());
      values.push_back(Ort::Value::CreateTensor<int64_t>(mem,&processed,1,&one,1));values.push_back(Ort::Value::CreateTensor<int64_t>(mem,&valid,1,&one,1));
      for(auto& state:states)values.push_back(state.Value());auto result=encoder->Run(ins,values,outs);
      auto shape=result[0].GetTensorTypeAndShapeInfo().GetShape();dim=shape[2];
      auto data=result[0].GetTensorData<float>();encoded.insert(encoded.end(),data,data+shape[1]*dim);
      auto b=result[1].GetTensorData<float>();bias.insert(bias.end(),b,b+shape[1]);
      processed=result[2].GetTensorData<int64_t>()[0];for(size_t i=0;i<states.size();++i)states[i]=Tensor::Copy(result[i+3]);
    }
    int64_t frames=(n+1)/2;int64_t dims[]={1,frames,dim},bdims[]={1,frames,1};
    auto out=Ort::Value::CreateTensor<float>(allocator,dims,3);std::copy_n(encoded.begin(),frames*dim,out.GetTensorMutableData<float>());
    auto len=Ort::Value::CreateTensor<int64_t>(allocator,&one,1);len.GetTensorMutableData<int64_t>()[0]=frames;
    auto blank=Ort::Value::CreateTensor<float>(allocator,bdims,3);std::copy_n(bias.begin(),frames,blank.GetTensorMutableData<float>());
    std::vector<Ort::Value> result;result.push_back(std::move(out));result.push_back(std::move(len));result.push_back(std::move(blank));return result;
  }
public:
  double load_ms;
  Engine(const std::string& dir,int threads=4) {
    auto start=std::chrono::steady_clock::now();streaming=std::ifstream(dir+"/encoder-stream.onnx").good();opts.SetIntraOpNumThreads(threads);opts.SetInterOpNumThreads(1);if(std::ifstream(dir+"/bounded-memory.flag").good()){opts.DisableCpuMemArena();opts.DisableMemPattern();/* Keep packed weights across streaming blocks. */}
    opts.AddConfigEntry("session.intra_op.allow_spinning","0");opts.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_EXTENDED);
    for(auto pair:std::vector<std::pair<const char*,std::unique_ptr<Model>*>>{{"frontend",&frontend},{"encoder",&encoder},{"decoder",&decoder},{"joiner",&joiner},{"registration",&registration}}) pair.second->reset(new Model(env,dir+"/"+((streaming && std::string(pair.first)=="encoder")?"encoder-stream":pair.first)+".onnx",opts));
    std::ifstream config(dir+"/runtime.txt");if(!(config>>blank>>unk>>context) || context!=2)throw std::runtime_error("missing or unsupported runtime.txt");
    std::ifstream vocab(dir+"/tokens-bytes.txt"); std::string line;
    while(std::getline(vocab,line)){std::istringstream s(line);int id;std::string hex;if(!(s>>id))continue;s>>hex;std::string raw;for(size_t i=0;i+1<hex.size();i+=2)raw+=static_cast<char>(std::stoi(hex.substr(i,2),nullptr,16));pieces[id]=raw;}
    load_ms=Ms(start);
  }
  Result Decode(Tensor& fb,Tensor& activity,Tensor& enroll) {
    Result r;r.load_ms=load_ms;auto start=std::chrono::steady_clock::now();
    std::vector<Ort::Value> rv;rv.push_back(enroll.Value());auto re=registration->Run({"fbank"},rv,{"embedding"});Tensor voice=Tensor::Copy(re[0]);
    auto frames=fb.shape.at(1);int64_t n=(frames-7)/2-3;if(n<1 || fb.shape.at(2)!=80 || activity.shape.at(1)<n)throw std::runtime_error("invalid feature lengths");
    int64_t cond_frames=streaming?((frames+63)/64)*32:n;
    Tensor ec({1,128,3,19}),fc({1,256,24}),conditioned({1,cond_frames,256});
    for(int64_t offset=0;offset<frames;offset+=64){
      Tensor x({1,77,80}),a({1,32,4});auto count=std::min<int64_t>(77,frames-offset);std::copy_n(fb.data.begin()+offset*80,count*80,x.data.begin());
      auto ac=std::max<int64_t>(0,std::min<int64_t>(32,activity.shape[1]-offset/2));std::copy_n(activity.data.begin()+std::min(offset/2,activity.shape[1])*4,ac*4,a.data.begin());
      std::vector<Ort::Value> v;v.push_back(x.Value());v.push_back(voice.Value());v.push_back(a.Value());v.push_back(ec.Value());v.push_back(fc.Value());
      auto out=frontend->Run({"x","voice","activity","embed_cache","film_cache"},v,{"conditioned","next_embed_cache","next_film_cache"});
      auto valid=std::max<int64_t>(0,std::min<int64_t>(32,cond_frames-offset/2));std::copy_n(out[0].GetTensorData<float>(),valid*256,conditioned.data.begin()+std::min(offset/2,cond_frames)*256);ec=Tensor::Copy(out[1]);fc=Tensor::Copy(out[2]);
    }
    r.frontend_ms=Ms(start);start=std::chrono::steady_clock::now();
    auto mem=Ort::MemoryInfo::CreateCpu(OrtArenaAllocator,OrtMemTypeDefault);int64_t one=1;std::vector<Ort::Value> ev;ev.push_back(conditioned.Value());ev.push_back(Ort::Value::CreateTensor<int64_t>(mem,&n,1,&one,1));
    auto encoded=streaming?Stream(conditioned,n):encoder->Run({"conditioned","lengths"},ev,{"encoder_out","encoder_out_lens","blank_bias"});auto shape=encoded[0].GetTensorTypeAndShapeInfo().GetShape();auto len=encoded[1].GetTensorData<int64_t>()[0];auto data=encoded[0].GetTensorData<float>();auto bias=encoded[2].GetTensorData<float>();r.encoder_ms=Ms(start);start=std::chrono::steady_clock::now();
    std::map<std::vector<int64_t>,double> hyps;hyps[{-1,blank}]=0;
    for(int64_t t=0;t<len;++t){
      std::vector<std::vector<int64_t>> paths;std::vector<double> scores;std::vector<int64_t> history;
      for(auto& p:hyps){paths.push_back(p.first);scores.push_back(p.second);history.insert(history.end(),p.first.end()-context,p.first.end());}
      int64_t batch=paths.size();int64_t hdims[]={batch,context};std::vector<Ort::Value> dv;dv.push_back(Ort::Value::CreateTensor<int64_t>(mem,history.data(),history.size(),hdims,2));auto dec=decoder->Run({"history"},dv,{"decoder_out"});
      Tensor enc({batch,shape[2]});for(int64_t b=0;b<batch;++b)std::copy_n(data+t*shape[2],shape[2],enc.data.begin()+b*shape[2]);
      std::vector<Ort::Value> jv;jv.push_back(enc.Value());jv.push_back(std::move(dec[0]));auto joined=joiner->Run({"encoder","decoder"},jv,{"logits"});auto js=joined[0].GetTensorTypeAndShapeInfo().GetShape();int64_t vocab=js[1];float* logits=joined[0].GetTensorMutableData<float>();
      std::vector<std::pair<double,int64_t>> top;
      for(int64_t b=0;b<batch;++b){auto row=logits+b*vocab;row[blank]+=bias[t];float max=*std::max_element(row,row+vocab);float sum=0;for(int64_t k=0;k<vocab;++k)sum+=std::exp(row[k]-max);float norm=std::log(sum);
        for(int64_t k=0;k<vocab;++k){double score=(row[k]-max-norm)+scores[b];if(top.size()<4 || score>top.back().first){top.push_back({score,b*vocab+k});std::sort(top.begin(),top.end(),[](auto&a,auto&b){return a.first>b.first;});if(top.size()>4)top.pop_back();}}
      }
      hyps.clear();for(auto p:top){auto path=paths[p.second/vocab];auto token=p.second%vocab;if(token!=blank && token!=unk)path.push_back(token);auto it=hyps.find(path);if(it==hyps.end())hyps[path]=p.first;else{double m=std::max(it->second,p.first);it->second=m+std::log(std::exp(it->second-m)+std::exp(p.first-m));}}
    }
    auto best=std::max_element(hyps.begin(),hyps.end(),[](auto&a,auto&b){return a.second/a.first.size()<b.second/b.first.size();});r.tokens.assign(best->first.begin()+context,best->first.end());for(auto token:r.tokens)r.text+=pieces.at(token);r.beam_ms=Ms(start);return r;
  }
};
} // namespace v136
