#pragma once
#include <numeric>
#include <sstream>
#include "heads.h"
#include <cstring>
#include <limits>
#include <iostream>
#include <iomanip>
#include <utility>
#include <set>
#include <ctime>
#include <optional>
namespace phone {
using namespace std;
using v139::Tensor;
using v139::Model;
using Floats=vector<float>;
using Vecs=vector<Floats>;
using Ids=vector<int64_t>;
using Clock=chrono::steady_clock;
using Time=Clock::time_point;
static inline double sec(Time t){return chrono::duration<double>(Clock::now()-t).count();}
static void check(bool ok,const string& why){if(!ok)throw runtime_error(why);}
static long kb(string tag) {
 ifstream f("/proc/self/status");string s;
 while(getline(f,s))if(s.rfind(tag,0)==0){long v;istringstream is(s.substr(tag.size()));if(is>>v)return v;}
 return -1;
}
template<typename T> static void take(istream& s,T* ptr,int n){
 s.read((char*)ptr,n*sizeof(T));check(s.good(),"short input");
}
static float dot(const float* x,const float* y,int n){
 float s=0;for(int i=0;i<n;i++)s+=x[i]*y[i];return s;
}
static float dot(const Floats& x,const Floats& y){check(x.size()==y.size(),"dot length");return dot(x.data(),y.data(),x.size());}
static void norm(Floats& x){float d=max(1e-7f,sqrt(dot(x,x)));for(float& a:x)a/=d;}
static Floats sub(const Floats& x,int i,int j){
 i=clamp(i,0,(int)x.size());j=clamp(j,i,(int)x.size());return Floats(x.begin()+i,x.begin()+j);
}
static double sumln(const float* x,int n){
 float peak=*max_element(x,x+n),s=0;
 for(int i=0;i<n;i++)s+=exp(x[i]-peak);
 return peak+log(s);
}
struct Linear {
 int in,out;Floats w,b;
 Linear(int i,int o):in(i),out(o),w(i*o),b(o){}
 void load(istream& f){take(f,w.data(),w.size());take(f,b.data(),b.size());}
 Floats operator()(const Floats& x)const{
  check(x.size()==in,"affine dimension");Floats y=b;
  for(int i=0;i<out;i++)y[i]+=dot(x.data(),w.data()+i*in,in);return y;
 }
};
struct Memory {Vecs k,v;};
struct LocalFilm{
 Linear query{260,64},key{256,64},value{256,64},no{64,1},out{64,512};
 explicit LocalFilm(string root){
  ifstream f(root+"/local.bin",ios::binary);
  for(auto l:{&query,&key,&value,&no,&out})l->load(f);
  check(f.peek()==EOF,"adapter trailing bytes");
 }
 Memory prepare(v139raw::RawFrontend& front,const Floats& w,const Floats& e){
  vector<pair<double,int>> picks;
  for(int i=0;i+16000<=w.size();i+=32000){
   int n=min(32000,(int)w.size()-i);double energy=0;
   for(int j=i;j<i+n;j++)energy+=w[j]*w[j];
   if(energy/n>1e-7)picks.emplace_back(-energy/n,i);
  }
  sort(picks.begin(),picks.end());Memory mem;
  for(int j=0;j<min(8,(int)picks.size());j++){
   int i=picks[j].second;auto v=front.Embed(sub(w,i,i+32000));
   mem.k.push_back(key(v));mem.v.push_back(value(v));
  }
  if(mem.k.empty()){mem.k.push_back(key(e));mem.v.push_back(value(e));}
  return mem;
 }
 void apply(const Memory& m,Tensor& y,const Tensor& a)const {
  check(y.data.size()==8192 && a.data.size()==128,"FiLM dims");
  Floats z(260);
  for(int t=0;t<32;t++){
   float* row=y.data.data()+t*256;
   double mu=accumulate(row,row+256,0.)/256.,v=0;
   for(int j=0;j<256;j++){z[j]=row[j]-mu; v+=z[j]*z[j];}
   float scale=1./sqrt(v/256+1e-5);
   for(int j=0;j<256;j++)z[j]*=scale;
   copy_n(a.data.data()+t*4,4,z.data()+256);
   auto q=query(z);Floats scores,sel(64,0);
   for(auto& x:m.k)scores.push_back(dot(q,x)/8);
   scores.push_back(no(q)[0]);float den=sumln(scores.data(),scores.size());
   for(int j=0;j<m.v.size();j++){
    float weight=exp(scores[j]-den);
    for(int k=0;k<64;k++)sel[k]+=weight*m.v[j][k];
   }
   auto u=out(sel);
   for(int k=0;k<256;k++)row[k]+=u[k]*z[k]+u[256+k];
  }
 }
};
struct Path {Ids history{-1,0};Ids times;float score=0;};
static string hexstr(const string& s){
 static const char* hex="0123456789abcdef";string ret;for(unsigned char c:s){ret+=hex[c>>4];ret+=hex[c&15];}return ret;
}
struct Runtime {
 int blank=0,unk=0,context=2; bool streaming=true;
 LocalFilm local;
 Ort::Env env{ORT_LOGGING_LEVEL_ERROR,"v155"};
 Ort::SessionOptions opts;
 unique_ptr<Model> embed,front,encoder,decoder,joiner,ctc,cam,vad;
 vector<string> pieces;
 vector<string> inNames,outNames;
 vector<const char*> ins,outs;
 vector<Ids> shapes;
 Floats bank,bankMu,previewAB;
 float alpha;
 Runtime(string dir,int threads,string prefix,bool causal):local(dir),pieces(8000),bank(356*192),bankMu(192,0){
  ifstream f(dir+"/alpha.bin",ios::binary);take(f,&alpha,1);
  previewAB.resize(4*768*16);
  ifstream pv(dir+"/preview.bin",ios::binary);take(pv,previewAB.data(),previewAB.size());
  ifstream cohort(dir+"/bank.bin",ios::binary);take(cohort,bank.data(),bank.size());
  for(int i=0;i<356;i++)for(int j=0;j<192;j++)bankMu[j]+=bank[i*192+j];
  for(auto& u:bankMu)u/=356;
  ifstream vocab(dir+"/tokens-bytes.txt");string line;
  while(getline(vocab,line)){
   istringstream ss(line);int i;string h;
   if(!(ss>>i))continue;ss>>h;
   for(int j=0;j+1<h.size();j+=2)pieces.at(i).push_back((char)stoi(h.substr(j,2),nullptr,16));
  }
  check(!pieces[7999].empty(),"empty vocabulary");
  opts.SetIntraOpNumThreads(threads);opts.SetInterOpNumThreads(1);opts.DisableCpuMemArena();opts.DisableMemPattern();
  opts.AddConfigEntry("session.intra_op.allow_spinning","0");opts.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_EXTENDED);
  auto load=[&](string n){return make_unique<Model>(env,dir+"/"+n+".onnx",opts);};
  embed=load("embed");front=load("frontend");encoder=load("encoder-stream");// Small per-frame heads avoid thread-pool dispatch and recycle scratch buffers.
  opts.SetIntraOpNumThreads(1);opts.EnableCpuMemArena();
  decoder=load("decoder");joiner=load("joiner");ctc=load("ctc");
  opts.DisableCpuMemArena();
  opts.SetIntraOpNumThreads(1);cam=load("campplus");vad=load("silero_vad");
  Ort::AllocatorWithDefaultOptions alloc;
  for(int i=0;i<encoder->session.GetInputCount();i++){
   auto s=encoder->session.GetInputNameAllocated(i,alloc);inNames.emplace_back(s.get());
   if(i>=4)shapes.push_back(encoder->session.GetInputTypeInfo(i).GetTensorTypeAndShapeInfo().GetShape());
  }
  for(int i=0;i<encoder->session.GetOutputCount();i++){
   auto s=encoder->session.GetOutputNameAllocated(i,alloc);outNames.emplace_back(s.get());
  }
  for(auto& a:inNames)ins.push_back(a.c_str());
  for(auto& a:outNames)outs.push_back(a.c_str());
 }
 string text(const Path& p,int n=-1)const{
  string s;
  for(int j=2;j<p.history.size()&&(n<0||j-2<n);j++)s+=pieces.at(p.history[j]);
  auto a=s.find_first_not_of(" \t\r\n");if(a==string::npos)return "";
  return s.substr(a,s.find_last_not_of(" \t\r\n")-a+1);
 }
 Floats speaker(const Floats& x){
  check(x.size()>=4800,"short verification audio");
  auto f=v139raw::Fbank(x,false);int n=f.shape[1];
  for(int k=0;k<80;k++){
   float s=0;for(int t=0;t<n;t++)s+=f.data[t*80+k];s/=n;
   for(int t=0;t<n;t++)f.data[t*80+k]-=s;
  }
  vector<Ort::Value> vec;vec.push_back(f.Value());
  auto out=cam->Run({"x"},vec,{"embedding"});auto y=Tensor::Copy(out[0]).data;
  check(y.size()==192,"cam dimension");norm(y);return y;
 }
 Tensor dec(Ids& history){
  int64_t dims[2]={(int64_t)history.size()/2,2};
  auto mem=Ort::MemoryInfo::CreateCpu(OrtArenaAllocator,OrtMemTypeDefault);
  vector<Ort::Value> v;v.push_back(Ort::Value::CreateTensor<int64_t>(mem,history.data(),history.size(),dims,2));
  auto r=decoder->Run({"history"},v,{"decoder_out"});return Tensor::Copy(r.front());
 }
 Tensor join(Tensor& enc,Tensor& dec){
  vector<Ort::Value> v;v.push_back(enc.Value());v.push_back(dec.Value());auto r=joiner->Run({"encoder","decoder"},v,{"logits"});return Tensor::Copy(r.front());
 }
};
struct Beam{
 Runtime& rt;vector<Path> paths{Path{}};
 explicit Beam(Runtime& r):rt(r){}
 const Path& best()const{
  return *max_element(paths.begin(),paths.end(),[](const Path& a,const Path& b){return a.score/a.history.size()<b.score/b.history.size();});
 }
 void add(const float* x,const float* bias,int n,int start,float boost=0){
  constexpr int V=8000;
  for(int t=0;t<n;t++){
   int B=paths.size();Ids ids;Tensor enc({B,768});
   for(int i=0;i<B;i++){
    auto& p=paths[i].history;ids.insert(ids.end(),p.end()-2,p.end());
    copy_n(x+t*768,768,enc.data.begin()+768*i);
   }
   auto d=rt.dec(ids);auto logits=rt.join(enc,d);
   check(logits.data.size()==B*V,"join dimensions");
   array<pair<float,int>,4> top;for(auto& p:top)p={-numeric_limits<float>::infinity(),0};
   for(int i=0;i<B;i++){
    auto z=logits.data.data()+V*i;z[0]+=bias[t];z[0]-=boost;
    float mx=*max_element(z,z+V);float s=0;for(int k=0;k<V;k++)s+=exp(z[k]-mx);float l=log(s);
    for(int k=0;k<V;k++){
     float a=paths[i].score+(z[k]-mx-l);
     if(a<=top[3].first)continue;
     int j=3;while(j>0&&a>top[j-1].first){top[j]=top[j-1];j--;}
     top[j]={a,i*V+k};
    }
   }
   vector<Path> now;
   for(auto [score,idx]:top){
    Path p=paths[idx/V];int token=idx%V;
    if(token){p.history.push_back(token);p.times.push_back(t+start);}
    p.score=score;
    auto it=find_if(now.begin(),now.end(),[&](auto& a){return a.history==p.history;});
    if(it==now.end())now.push_back(move(p));
    else it->score=max(it->score,p.score)+log1p(exp(-abs(it->score-p.score)));
   }
   paths=move(now);
  }
 }
};
} // phone
