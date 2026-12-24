#pragma once
#include <future>
#include "core.h"
#include "enrollment.h"
#include "target_turn_guard.h"
namespace phone {
using Feature=map<string,double>;
using Names=vector<string>;
using Scores=vector<double>;
template<size_t N,size_t M,size_t T> double predict(const Feature& feat,const vscore::Coef (&co)[N], const vscore::Cell (&tr)[M],const int (&starts)[T],double z,double v){
 array<float,N> x;
 for(size_t i=0;i<N;i++){
  const auto& c=co[i];
  check(feat.count(c.key),string("missing evidence ")+c.key);
  x[i]=feat.at(c.key);check(isfinite(x[i]),string("invalid evidence ")+c.key);
  z+=c.w*clamp((x[i]-c.m)/c.s,-4.,4.);
 }
 for(int i:starts){
  while(tr[i].k>=0){auto& t=tr[i];i=x[t.k]<=t.val?t.lo:t.hi;}
  v+=tr[i].val;
 }
 return 1./(1.+exp(-.5*(clamp(z,-10.,10.)+clamp(v,-10.,10.))));
}
static float avg(const Floats& x){return accumulate(x.begin(),x.end(),0.)/x.size();}
static float sd(const Floats& x){double m=avg(x),v=0;for(auto f:x)v+=(f-m)*(f-m);return sqrt(v/x.size());}
static void names(Feature& x,string pre,const Names& keys,const Floats& values){
 check(keys.size()==values.size(),"evidence length");for(int i=0;i<keys.size();i++)x[pre+keys[i]]=values[i];
}
static void pool(Feature& x,string pre,const Names& keys,const Vecs& v,const Ids& idx){
 check(!idx.empty(),"empty pooling");
 for(int j=0;j<keys.size();j++){
  double sum=0,peak=-1e30;for(int i:idx){double f=v.at(i).at(j);sum+=f;peak=max(f,peak);}
  x[pre+"avg_"+keys[j]]=sum/idx.size();x[pre+"pk_"+keys[j]]=peak;
 }
}
static Ids rangeids(int i,int j){Ids ids(max(0,j-i));iota(ids.begin(),ids.end(),i);return ids;}
static double tick(int frame){return .0425+.04*frame;}
static float fp16(float f){__fp16 v=f;return (float)v;}
static int sample(double t){return (int)llround(t*16000);}
struct Slice {vector<array<float,4>> cues;vector<v139raw::SlotFrame> slotActivity;};
struct Evidence{
 Vecs scores,tok,diar;
 explicit Evidence(Runtime& r,const Path& cand,const Floats& enc,const Floats& bias,const Slice& raw){
  int T=bias.size(),L=cand.times.size();
  Tensor x({T,768});x.data=enc;
  vector<Ort::Value> vv;vv.emplace_back(x.Value());
  auto c=r.ctc->Run({"x"},vv,{"y"});auto ct=c[0].GetTensorData<float>();
  Ids bos{-1,0};auto init=r.dec(bos);
  Tensor initBatch({T,init.shape.back()});
  for(int i=0;i<T;i++)copy(init.data.begin(),init.data.end(),initBatch.data.begin()+init.data.size()*i);
  auto j=r.join(x,initBatch);
  for(int t=0;t<T;t++){
   int idx=min((int)raw.cues.size()-1,4+t*4);auto a=raw.cues.at(idx),d=raw.slotActivity.at(idx).probabilities;
   for(auto& u:a)u=fp16(u);for(auto& u:d)u=fp16(u);
   diar.emplace_back(d.begin(),d.end());sort(d.begin(),d.end(),greater<float>());
   auto l=ct+t*8000;auto q=j.data.data()+t*8000;q[0]+=bias[t];
   auto peak=[](const float* p){return fp16(*max_element(p+1,p+8000)-p[0]);};
   auto mass=[](const float* p){return fp16(sumln(p+1,7999)-p[0]);};
   Floats f{a[0],a[1],a[2],a[3],d[0],d[1],fp16(1-bias[t]/r.alpha),peak(l),mass(l),peak(q),mass(q),a[0]*a[3],a[0]-a[1],d[0]-d[1]};
   for(float& u:f)u=clamp(u,-18.f,18.f);
   scores.emplace_back(move(f));
  }
  Ids history;Tensor sel({L,768});
  for(int j=0;j<L;j++){
   history.push_back(cand.history[j]);history.push_back(cand.history[j+1]);
   copy_n(enc.data()+cand.times[j]*768,768,sel.data.data()+j*768);
  }
  auto d=r.dec(history);auto logits=r.join(sel,d);
  for(int j=0;j<L;j++){
   int t=cand.times[j],id=cand.history[2+j];auto z=logits.data.data()+j*8000;
   float y=z[id];z[0]+=bias[t];const float* cc=ct+t*8000;
   Floats f{y-z[0],(float)(y-sumln(z,8000)),(float)(y-sumln(z+1,7999)),y-*max_element(z+1,z+8000),cc[id]-cc[0]};
   for(auto& u:f)u=clamp(roundf(u*100000)/100000,-18.f,18.f);tok.emplace_back(move(f));
  }
 }
};
struct Decision{string text;double p=-1;Scores q;int kept=0;TargetTurnGuard::Mask excluded;};
struct Verify{
 // Experimental full-utterance gate. The fused classifier cannot override it.
 static constexpr float kOwnerFloor = 0.30f;
 bool acceptsOwner(const Floats& pcm) const {
   if(pcm.size()<4800)return false;
   const float cosine=dot(e,r.speaker(pcm));
   return std::isfinite(cosine) && cosine>=kOwnerFloor;
 }
 Runtime& r;Floats e,center;Vecs refs;float em,es;
 pair<float,float> zparam(const Floats& w) const {
  Floats vals;for(int j=0;j<356;j++)vals.push_back(dot(w.data(),r.bank.data()+j*192,192));
  sort(vals.begin(),vals.end());auto best=sub(vals,313,353);return {avg(best),max(.025f,sd(best))};
 }
 Floats centered(Floats x)const{for(int j=0;j<192;j++)x[j]-=r.bankMu[j];norm(x);return x;}
 explicit Verify(Runtime& rt,const Floats& reg,const Enrollment* cached=nullptr):r(rt){
  if(cached){e=cached->cam;center=cached->center;em=cached->em;es=cached->es;refs=cached->refs;return;}
  e=r.speaker(reg);center=centered(e);tie(em,es)=zparam(e);
  if(reg.size()>=96000)for(int i=0;i+32000<=reg.size();i+=64000)refs.push_back(r.speaker(sub(reg,i,i+64000)));
  if(refs.empty())refs.push_back(e);
 }
 Floats compare(const Floats& x)const{
  auto [wm,ws]=zparam(x);float c=dot(x,e);
  return {c,dot(centered(x),center),.5f*((c-wm)/ws+(c-em)/es),c-em,c-wm,em,wm,es,ws};
 }
 Floats near(const Floats& wave)const{
  if(wave.size()<4800)return Floats(3,-.35f);
  auto v=r.speaker(wave);Floats s;for(auto& y:refs)s.push_back(dot(y,v));
  Floats res{dot(e,v),avg(s),*max_element(s.begin(),s.end())};
  for(auto& f:res)f=roundf(f*1e5f)*1e-5f;return res;
 }
 Floats crop(const Floats& w,const Ids& fr,int i,int j)const{
  vector<pair<int,int>> spans;
  for(int z=i;z<j;z++){
   int a=max(0,sample(tick(fr[z])-.32)),b=min((int)w.size(),sample(tick(fr[z])+.16));
   if(spans.size()&&spans.back().second>=a)spans.back().second=b;
   else spans.emplace_back(a,b);
  }
  Floats p;for(auto [a,b]:spans)if(a<b)p.insert(p.end(),w.begin()+a,w.begin()+b);
  if(p.size()>160000)p.resize(160000);
  if(p.size()<5600){int a=max(0,min((int)w.size()-8000,sample(tick(fr.at(i))-.32)));p=sub(w,a,a+8000);}
  return p;
 }
 Decision apply(const Floats& w,const Path& p,bool retry,const Evidence& a,TargetTurnGuard* guard=nullptr)const {
  using namespace vscore;
  const Names K{"target","other","overlap","cos","diar1","diar2","activity","ctc","cmass","rnnt","rmass","ident","gap","exclusive"};
  const Names TK{"margin","logp","nblogp","rel","ctcmargin"};
  const Names C{"cos","center","norm","e_delta","w_delta","em","wm","es","ws"};
  Names CP=C;CP.insert(CP.end(),{"prev","prev_max","anchor","peak","drop"});
  auto& fr=p.times;int L=fr.size(),T=a.scores.size();
  Ids starts{0};for(int j=1;j<L;j++)if(tick(fr[j])-tick(fr[j-1])>.32||tick(fr[j])-tick(fr[starts.back()])>1.64)starts.push_back(j);
  starts.push_back(L);
  Feature seq;vector<Feature> groups;Vecs vecs;Floats links;
  auto window=[&](double lo,double hi){
   int n=w.size(),a=max(0,sample(lo)),b=min(n,sample(hi));
   if(b-a<7680){a=max(0,min(a,n-7680));b=min(n,max(b,a+7680));}return sub(w,a,b);
  };
  for(int m=0;m<starts.size()-1;m++){
   int i=starts[m],j=starts[m+1];
   double t0=tick(fr[i]),t1=tick(fr[j-1]);
   // Independent CAM++ windows use separate inputs and the same read-only session.
   auto contextTask=std::async(std::launch::async,[this,x=window(t0-.96,t1+.64)]{return near(x);});
   auto word=near(window(t0-.48,t1+.20));
   auto ctx=contextTask.get();
   Floats votes(4,0);
   for(int h=i;h<j;h++)for(int k=0;k<4;k++)votes[k]+=a.diar[fr[h]][k];
   for(auto& v:votes)v/=(j-i);int k=max_element(votes.begin(),votes.end())-votes.begin();
   Ids sel;
   for(int t=0;t<T;t++){
    auto& d=a.diar[t];
    if(tick(t)>=t0-3.2&&tick(t)<=t1+.64&&d[k]>=.5f&&count_if(d.begin(),d.end(),[](float u){return u>=.5f;})==1)sel.push_back(t);
   }
   Floats pcm;
   if(sel.size()*.04>=.56&&votes[k]>.32){
    for(int l=max(0,(int)sel.size()-64);l<sel.size();){
     int h=l;while(h+1<sel.size()&&sel[h+1]==sel[h]+1)h++;
     int b=max(0,sample(tick(sel[l])-.02)),c=min((int)w.size(),sample(tick(sel[h])+.02));
     if(c>b)pcm.insert(pcm.end(),w.begin()+b,w.begin()+c);l=h+1;
    }
   }
   auto cropTask=std::async(std::launch::async,[this,x=crop(w,fr,i,j)]{return r.speaker(x);});
   auto sl=near(pcm);Feature g;
   const Names S{"full","avg","max"};
   names(g,"ca_word_",S,word);names(g,"ca_ctx_",S,ctx);names(g,"ca_slot_",S,sl);
   g["ca_best"]=max({word[0],ctx[0],sl[0]});g["ca_both"]=.5*(word[0]+ctx[0]);
   pool(g,"emit_",K,a.scores,Ids(fr.begin()+i,fr.begin()+j));
   pool(g,"zone_",K,a.scores,rangeids(max<int>(0,fr[i]-8),min<int>(T,fr[j-1]+5)));
   pool(g,"lex_",TK,a.tok,rangeids(i,j));
   g["diar_top"]=votes[k];g["strength"]=log1p(j-i);
   g["gap_before"]=i>0?min(2.,(fr[i]-fr[i-1])*.04):0.;
   g["has_previous"]=i>0;g["boost"]=retry;
   auto x=cropTask.get();auto z=compare(x);
   if(m){
    Floats corr;for(auto& v:vecs)corr.push_back(dot(v,x));
    int h=max_element(links.begin(),links.end())-links.begin();
    z.insert(z.end(),{corr.back(),*max_element(corr.begin(),corr.end()),corr[h],links[h],links[h]-z[0]});
   }else z.resize(14,0);
   vecs.push_back(x);links.push_back(z[0]);
   for(auto& k:z)k=roundf(k*1e6f)/1e6f;
   names(g,"ca_pool_",CP,z);groups.push_back(move(g));
  }
  for(auto& [name,_]:groups[0]){
   double sum=0,peak=-1e30;
   for(auto& g:groups){double v=g.at(name);sum+=v;peak=max(v,peak);}
   bool local=name.rfind("ca_pool_",0)==0;
   seq[(local?"global_mean_":"g_avg_")+name]=sum/groups.size();
   seq[(local?"global_peak_":"g_pk_")+name]=peak;
  }
  pool(seq,"a_",K,a.scores,fr);pool(seq,"j_",TK,a.tok,rangeids(0,L));
  seq["count"]=log1p(L);seq["boost"]=retry;
  auto joined=r.speaker(crop(w,fr,0,L));Floats means(192,0);
  for(auto& v:vecs)for(int k=0;k<192;k++)means[k]+=v[k];
  for(auto& u:means)u/=vecs.size();norm(means);
  Floats spread;for(auto& v:vecs)spread.push_back(dot(v,means));
  names(seq,"ca_joined_",C,compare(joined));names(seq,"ca_mean_",C,compare(means));
  seq["ca_coherence"]=avg(spread);seq["ca_mincoh"]=*min_element(spread.begin(),spread.end());seq["ca_std"]=sd(links);
  for(auto& [k,v]:seq)if(k.rfind("ca_",0)==0)v=round(v*1e6)/1e6;
  Decision h;h.p=predict(seq,Cseq,Tseq,Sseq,biasseq,offsetseq);
  for(auto& g:groups)h.q.push_back(predict(g,Clocal,Tlocal,Slocal,biaslocal,offsetlocal));
  if(h.p<(retry?rescue:keep))return h;
  h.text=r.text(p);h.kept=L;
  for(int m=1;m<(int)groups.size();m++){
   int j=starts[m];if((fr[j]-fr[j-1])*.04<gap)continue;
   double a=*max_element(h.q.begin(),h.q.begin()+m),b=*max_element(h.q.begin()+m,h.q.end());
   string prefix=r.text(p,j);
   if(tail>0&&a>=.5&&b<tail&&a-b>.32&&!prefix.empty()&&h.text.rfind(prefix,0)==0){
    h.text=prefix;h.kept=j;break;
   }
  }
  if (guard && h.kept) {
    vector<TurnGroup> turns;
    for (size_t m=0; m<groups.size() && starts[m]<h.kept; ++m) {
      const auto& g=groups[m];
      turns.push_back({static_cast<int>(starts[m]), static_cast<int>(starts[m+1]),
        g.at("ca_pool_cos"), g.at("ca_word_full"), g.at("ca_ctx_full"), g.at("ca_slot_full"),
        g.at("ca_pool_prev"), g.at("emit_avg_target"), g.at("emit_avg_other")});
    }
    h.excluded=guard->exclusions(fr,turns,seq.at("ca_joined_cos"),seq.at("ca_mean_cos"),retry,gap);
  }
  return h;
 }
};
}
