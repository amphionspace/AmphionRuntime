#pragma once
// Cache contains only enrollment-derived values, never stream or decoder state.
namespace phone {
struct Enrollment {
 Floats identity,cam,center;
 Vecs refs;
 Memory local;
 float em=0,es=0;
 using Bytes=vector<uint8_t>;
 static uint64_t checksum(uint64_t h,const void* p,size_t n){
   auto b=static_cast<const uint8_t*>(p);
   while(n--)h=(h^*b++)*1099511628211ULL;
   return h;
 }
 static uint64_t signature(const Floats& pcm,const Bytes& data){
   // Seed binds format, extraction settings, identity/CAM++/bank/FiLM assets.
   auto x=checksum(0x79c4dbd0036e3a12ULL,pcm.data(),pcm.size()*sizeof(float));
   return checksum(x,data.data()+8,data.size()-8);
 }
 Bytes encode(const Floats& pcm)const{
   Bytes b(8);
   b.push_back(local.k.size());b.push_back(refs.size());
   auto put=[&](const Floats& f){
     auto p=reinterpret_cast<const uint8_t*>(f.data());
     b.insert(b.end(),p,p+4*f.size());
   };
   put(identity);put(cam);put(center);put(Floats{em,es});
   for(auto& a:local.k)put(a);
   for(auto& a:local.v)put(a);
   for(auto& a:refs)put(a);
   auto hash=signature(pcm,b);memcpy(b.data(),&hash,8);return b;
 }
 bool restore(const Floats& pcm,const Bytes& b){
   if(b.size()<10)return false;
   int k=b[8],n=b[9];
   if(k<1||k>8||n<1||n>15||b.size()!=10+4*(256+384+2+128*k+192*n))return false;
   uint64_t hash;memcpy(&hash,b.data(),8);if(hash!=signature(pcm,b))return false;
   size_t pos=10;
   auto take=[&](size_t size){
     Floats f(size);memcpy(f.data(),b.data()+pos,size*4);pos+=size*4;
     for(auto x:f)if(!isfinite(x))throw runtime_error("invalid cached feature");
     return f;
   };
   identity=take(256);cam=take(192);center=take(192);auto stats=take(2);em=stats[0];es=stats[1];
   for(int i=0;i<k;i++)local.k.push_back(take(64));
   for(int i=0;i<k;i++)local.v.push_back(take(64));
   for(int i=0;i<n;i++)refs.push_back(take(192));
   return es>0;
 }
};
}
