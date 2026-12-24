#include "streaming.h"
#include <node_api.h>
#include <atomic>
#include <thread>
#include <set>
#include <mutex>
#include <sys/resource.h>
namespace {
struct Memory {long rss=0,anon=0,hwm=0;};
Memory ReadMemory(){Memory m;std::ifstream f("/proc/self/status");std::string line;while(std::getline(f,line)){std::istringstream s(line);std::string key;long n;if(s>>key>>n){if(key=="VmRSS:")m.rss=n;if(key=="RssAnon:")m.anon=n;if(key=="VmHWM:")m.hwm=n;}}return m;}
struct Sampler {std::atomic<bool> stop{false};std::atomic<long> peak{0};std::thread worker;Sampler():worker([this](){while(!stop){peak.store(std::max(peak.load(),ReadMemory().rss));std::this_thread::sleep_for(std::chrono::milliseconds(5));}}){}~Sampler(){stop=true;worker.join();}};
struct Context {std::shared_ptr<v139raw::RawFrontend> raw;std::unique_ptr<phone::Runtime> asr;std::string directory;bool bounded=false;Context(const std::string& dir,int threads):directory(dir){bounded=std::ifstream(dir+"/bounded-memory.flag").good();raw=std::make_shared<v139raw::RawFrontend>(dir,2);asr=std::make_unique<phone::Runtime>(dir,2,"",true);}};
std::unique_ptr<Context> context;std::atomic<bool> busy{false};
std::map<int64_t,std::unique_ptr<v139::IncrementalEngine>> streams;
struct ScoreBoundary {int64_t start=0,end=0,speechEnd=0;};
std::mutex scoreBoundaryMutex;
std::map<int64_t,std::deque<ScoreBoundary>> scoreBoundaries;
std::mutex partialMutex;std::map<int64_t,std::deque<v139::PartialSnapshot>> partialSnapshots;
std::set<int64_t> failedStreams;int64_t nextStreamId=1;
struct DiarContext {std::shared_ptr<v139raw::RawFrontend> raw;v139raw::IncrementalFrontend front;int64_t samples=0;bool finished=false;DiarContext(const std::string&dir,const std::vector<float>&reg,int threads):raw(context&&context->directory==dir?context->raw:std::make_shared<v139raw::RawFrontend>(dir,2)),front(*raw,reg,false){}};
std::map<int64_t,std::unique_ptr<DiarContext>> diarStreams;
std::unique_ptr<Sampler> monitor;
struct Task {phone::Enrollment::Bytes cache; bool cacheHit=false;std::vector<v139raw::SlotFrame> slotFrames;int64_t diarSamples=0;int operation=0,threads=4;std::string directory,error,memoryMode;std::vector<float> enroll,wave;v139::HotwordConfig hotwords;v139::StreamingResult result;int64_t streamId=0;bool final=false,earlyScores=false,earlyPartials=false,targetEndpoints=false,sharedPreview=false;double endpointSilenceMs=800;int64_t maxUtteranceSamples=320000;Memory before,after;long peak=0;double load=0,total=0,prepare=0;std::map<std::string,double> stages;napi_deferred deferred;napi_async_work work;};
std::string String(napi_env env,napi_value value){size_t n=0;napi_get_value_string_utf8(env,value,nullptr,0,&n);std::vector<char>s(n+1);napi_get_value_string_utf8(env,value,s.data(),s.size(),&n);return {s.data(),n};}
bool Defined(napi_env e,napi_value v){napi_valuetype type=napi_undefined;return napi_typeof(e,v,&type)==napi_ok&&type!=napi_undefined;}
bool Pcm(napi_env env,napi_value value,std::vector<float>& out,bool allowEmpty=false,size_t maxSamples=std::numeric_limits<size_t>::max()){napi_typedarray_type type;size_t reported=0,offset=0;void*data=nullptr;napi_value buffer;if(napi_get_typedarray_info(env,value,&type,&reported,&data,&buffer,&offset)!=napi_ok||type!=napi_float32_array)return false;void*backing=nullptr;size_t capacity=0;if(napi_get_arraybuffer_info(env,buffer,&backing,&capacity)!=napi_ok)return false;napi_value v;uint32_t bytes=0;if(napi_get_named_property(env,value,"byteLength",&v)!=napi_ok||napi_get_value_uint32(env,v,&bytes)!=napi_ok||(!bytes&&!allowEmpty)||bytes%4||offset>capacity||bytes>capacity-offset||bytes/4>maxSamples)return false;if(!bytes){out.clear();return true;}if(!data)return false;auto p=static_cast<float*>(data);out.assign(p,p+bytes/4);return std::all_of(out.begin(),out.end(),[](float x){return std::isfinite(x);});}
void Number(napi_env e,napi_value out,const char*k,double x){napi_value v;napi_create_double(e,x,&v);napi_set_named_property(e,out,k,v);}
void Text(napi_env e,napi_value out,const char*k,const std::string& s){napi_value v;napi_create_string_utf8(e,s.data(),s.size(),&v);napi_set_named_property(e,out,k,v);}
napi_value Queue(napi_env env,std::unique_ptr<Task> task){
 bool expected=false;if(!busy.compare_exchange_strong(expected,true)){napi_throw_error(env,"BUSY","native operation in flight");return nullptr;}
 napi_value promise,name;napi_create_promise(env,&task->deferred,&promise);napi_create_string_utf8(env,"v139Profile",NAPI_AUTO_LENGTH,&name);
 auto status=napi_create_async_work(env,nullptr,name,[](napi_env,void*ptr){auto&t=*static_cast<Task*>(ptr);t.before=ReadMemory();auto start=std::chrono::steady_clock::now();std::unique_ptr<Sampler> sampler;if(t.operation==0||t.operation==1)sampler=std::make_unique<Sampler>();v139::stage_ms.clear();v139::trace_path=context&&std::ifstream(context->directory+"/diagnostic.flag").good()?context->directory+"/runtime-phase.txt":"";try{
  if(t.operation==0){if(context)throw std::runtime_error("unload model before loading");context=std::make_unique<Context>(t.directory,t.threads);t.load=v139::Ms(start);}
  else if(t.operation==2){if(!streams.empty())throw std::runtime_error("BUSY: close all active streams before unload");context.reset();}
  else if(t.operation==3){
    if(!context)throw std::runtime_error("model not loaded");
    if(nextStreamId>9007199254740991LL)throw std::runtime_error("streamId space exhausted");
    if(!t.hotwords.lines.empty()){t.hotwords.tokensPath=context->directory+"/tokens.txt";if(t.hotwords.vocabPath.empty())t.hotwords.vocabPath=context->directory+"/bbpe.vocab";}
    phone::Enrollment enrollment;
    t.cacheHit=enrollment.restore(t.enroll,t.cache);
    t.cache.clear();
    auto created=std::make_unique<v139::IncrementalEngine>(*context->asr,*context->raw,t.enroll,t.endpointSilenceMs,t.maxUtteranceSamples,t.hotwords,t.targetEndpoints,t.cacheHit?&enrollment:nullptr);created->sharedPreview=t.sharedPreview;
    if(!t.cacheHit)t.cache=created->ExportEnrollment(t.enroll);
    t.result.hotwordCount=created->HotwordCount();t.result.hotwordUnknownRows=created->HotwordUnknownRows();
    const int64_t id=nextStreamId;
    if(t.earlyScores){created->SetEndpointObserver([id](const v139::Endpoint& ep){
      std::lock_guard<std::mutex> lock(scoreBoundaryMutex);
      auto it=scoreBoundaries.find(id);if(it==scoreBoundaries.end())return;
      if(it->second.size()>=128)throw std::runtime_error("score boundary queue capacity exceeded");
      it->second.push_back({ep.startSample,ep.endSample,ep.speechEndSample});
    });
    {std::lock_guard<std::mutex> lock(scoreBoundaryMutex);scoreBoundaries.emplace(id,std::deque<ScoreBoundary>{});}}
    if(t.earlyPartials){
      {std::lock_guard<std::mutex> lock(partialMutex);partialSnapshots.emplace(id,std::deque<v139::PartialSnapshot>{});}
      created->SetPartialObserver([id](const v139::PartialSnapshot& snapshot){std::lock_guard<std::mutex> lock(partialMutex);auto it=partialSnapshots.find(id);if(it==partialSnapshots.end())return;if(it->second.size()>=128)throw std::runtime_error("partial snapshot capacity exceeded");it->second.push_back(snapshot);});
    }
    streams.emplace(id,std::move(created));++nextStreamId;t.streamId=id;
  }
  else if(t.operation==4){
    auto it=streams.find(t.streamId);if(it==streams.end())throw std::runtime_error("invalid streamId");if(failedStreams.count(t.streamId))throw std::runtime_error("stream failed; closeStream required");
    try{t.result=it->second->Accept(t.wave,t.final);}catch(...){failedStreams.insert(t.streamId);throw;}
  }
  else if(t.operation==6){if(nextStreamId>9007199254740991LL)throw std::runtime_error("streamId exhausted");auto stream=std::make_unique<DiarContext>(t.directory,t.enroll,t.threads);t.streamId=nextStreamId++;diarStreams.emplace(t.streamId,std::move(stream));}
  else if(t.operation==7){auto it=diarStreams.find(t.streamId);if(it==diarStreams.end()||it->second->finished)throw std::runtime_error("invalid/finished diarization stream");auto&d=*it->second;d.front.activity.clear();d.front.slotActivity.clear();d.front.Accept(t.wave.data(),t.wave.size(),t.final);d.samples+=t.wave.size();d.finished=t.final;t.slotFrames.swap(d.front.slotActivity);d.front.activity.clear();d.front.DiscardCues(d.front.CueEnd());t.diarSamples=d.samples;}
  else if(t.operation==8){diarStreams.erase(t.streamId);}
  else if(t.operation==5){auto it=streams.find(t.streamId);if(it==streams.end())throw std::runtime_error("invalid streamId");streams.erase(it);failedStreams.erase(t.streamId);{std::lock_guard<std::mutex> lock(scoreBoundaryMutex);scoreBoundaries.erase(t.streamId);}{std::lock_guard<std::mutex> lock(partialMutex);partialSnapshots.erase(t.streamId);}}
  else {if(!streams.empty())throw std::runtime_error("BUSY: close all active streams before recognize");if(!context)throw std::runtime_error("model not loaded");v139::IncrementalEngine stream(*context->asr,*context->raw,t.enroll,0,std::max<int64_t>(320000,t.wave.size()+160));t.result=stream.Accept(t.wave,true);}
 }catch(const std::exception&e){t.error=e.what();}t.memoryMode=context&&context->bounded?"bounded:arena-off,pattern-off,prepack-off":"default";t.total=v139::Ms(start);t.after=ReadMemory();t.peak=std::max((sampler?sampler->peak.load():0),std::max(t.before.rss,t.after.rss));t.stages=v139::stage_ms;
 },[](napi_env e,napi_status status,void*ptr){std::unique_ptr<Task>t(static_cast<Task*>(ptr));busy=false;napi_value out;napi_create_object(e,&out);if(status!=napi_ok&&t->error.empty())t->error="native async failed";
 Text(e,out,"status",t->error.empty()?"OK":"FAIL");Text(e,out,"error",t->error);Text(e,out,"text",t->result.text);Text(e,out,"ortVersion",Ort::GetVersionString());Text(e,out,"memoryMode",t->memoryMode);
 if(t->operation==3 && t->error.empty()){
   Number(e,out,"cacheHit",t->cacheHit?1:0);
   if(!t->cacheHit){
     void* data=nullptr;napi_value buffer;
     if(napi_create_arraybuffer(e,t->cache.size(),&data,&buffer)==napi_ok && data){
       memcpy(data,t->cache.data(),t->cache.size());napi_set_named_property(e,out,"enrollmentCache",buffer);
     }
   }
 }
 Number(e,out,"operation",t->operation);Number(e,out,"loadMs",t->load);Number(e,out,"prepareMs",t->prepare);Number(e,out,"frontendMs",t->result.frontend_ms);Number(e,out,"encoderMs",t->result.encoder_ms);Number(e,out,"beamMs",t->result.beam_ms);Number(e,out,"totalMs",t->total);
 Number(e,out,"rssBeforeKiB",t->before.rss);Number(e,out,"rssAfterKiB",t->after.rss);Number(e,out,"anonAfterKiB",t->after.anon);Number(e,out,"sampledPeakRssKiB",t->peak);Number(e,out,"processHighWaterKiB",t->after.hwm);Number(e,out,"mixtureSamples",t->wave.size());Number(e,out,"registrationSamples",t->enroll.size());
 napi_value stages;napi_create_object(e,&stages);for(auto&p:t->stages)Number(e,stages,p.first.c_str(),p.second);napi_set_named_property(e,out,"stages",stages);
 napi_value slotRows;napi_create_array_with_length(e,t->slotFrames.size(),&slotRows);for(size_t i=0;i<t->slotFrames.size();++i){napi_value row,prob;napi_create_object(e,&row);Number(e,row,"time",t->slotFrames[i].time);napi_create_array_with_length(e,4,&prob);for(int k=0;k<4;++k){napi_value v;napi_create_double(e,t->slotFrames[i].probabilities[k],&v);napi_set_element(e,prob,k,v);}napi_set_named_property(e,row,"probabilities",prob);napi_set_element(e,slotRows,i,row);}napi_set_named_property(e,out,"slotFrames",slotRows);Number(e,out,"diarSamples",t->diarSamples);
 Number(e,out,"hotwordCount",t->result.hotwordCount);Number(e,out,"hotwordUnknownRows",t->result.hotwordUnknownRows);
 Text(e,out,"previewText",t->result.previewText);Text(e,out,"pendingText",t->result.pendingText);Number(e,out,"pendingTokenStart",t->result.pendingTokenStart);Number(e,out,"streamId",t->streamId);Number(e,out,"acceptedSamples",t->result.acceptedSamples);Number(e,out,"processedFrames",t->result.processedFrames);Number(e,out,"bufferedSamples",t->result.bufferedSamples);Number(e,out,"bufferedFbankFrames",t->result.bufferedFbankFrames);Number(e,out,"bufferedCueFrames",t->result.bufferedCueFrames);Number(e,out,"bufferedEncoderChunks",t->result.bufferedEncoderChunks);Number(e,out,"speechObservedThroughSample",t->result.speechObservedThroughSample);
 napi_value flag;napi_get_boolean(e,t->result.isFinal,&flag);napi_set_named_property(e,out,"isFinal",flag);napi_get_boolean(e,t->result.isLast,&flag);napi_set_named_property(e,out,"isLast",flag);
 auto arrays=[&](napi_value obj,const auto& tokens,const auto& texts,const auto& stamps){napi_value ids,tt,ts;napi_create_array_with_length(e,tokens.size(),&ids);napi_create_array_with_length(e,texts.size(),&tt);napi_create_array_with_length(e,stamps.size(),&ts);for(size_t i=0;i<tokens.size();++i){napi_value v;napi_create_int64(e,tokens[i],&v);napi_set_element(e,ids,i,v);}for(size_t i=0;i<texts.size();++i){napi_value v;napi_create_string_utf8(e,texts[i].data(),texts[i].size(),&v);napi_set_element(e,tt,i,v);}for(size_t i=0;i<stamps.size();++i){napi_value v;napi_create_double(e,stamps[i],&v);napi_set_element(e,ts,i,v);}napi_set_named_property(e,obj,"tokens",ids);napi_set_named_property(e,obj,"tokenTexts",tt);napi_set_named_property(e,obj,"timestamps",ts);};
 arrays(out,t->result.tokens,t->result.tokenTexts,t->result.timestamps);
 napi_value activity;napi_create_array_with_length(e,t->result.activity.size(),&activity);for(size_t i=0;i<t->result.activity.size();++i){const auto&a=t->result.activity[i];napi_value v;napi_create_object(e,&v);Number(e,v,"time",a.time);Number(e,v,"target",a.target);Number(e,v,"other",a.other);Number(e,v,"overlap",a.overlap);if(std::isfinite(a.identitySimilarity))Number(e,v,"identitySimilarity",a.identitySimilarity);napi_set_element(e,activity,i,v);}napi_set_named_property(e,out,"activity",activity);
 napi_value endpoints;napi_create_array_with_length(e,t->result.endpoints.size(),&endpoints);for(size_t i=0;i<t->result.endpoints.size();++i){const auto&a=t->result.endpoints[i];napi_value v;napi_create_object(e,&v);Number(e,v,"startSample",a.startSample);Number(e,v,"endSample",a.endSample);Number(e,v,"speechEndSample",a.speechEndSample);Number(e,v,"tokenStart",a.tokenStart);Number(e,v,"tokenEnd",a.tokenEnd);Text(e,v,"text",a.text);Text(e,v,"reason",a.reason);Text(e,v,"ownerStatus",a.ownerStatus);arrays(v,a.tokens,a.tokenTexts,a.timestamps);napi_set_element(e,endpoints,i,v);}napi_set_named_property(e,out,"endpoints",endpoints);
 napi_value ids;napi_create_array_with_length(e,t->result.tokens.size(),&ids);for(size_t i=0;i<t->result.tokens.size();++i){napi_value id;napi_create_int32(e,t->result.tokens[i],&id);napi_set_element(e,ids,i,id);}napi_set_named_property(e,out,"tokens",ids);napi_resolve_deferred(e,t->deferred,out);napi_delete_async_work(e,t->work);
 },task.get(),&task->work);
 if(status!=napi_ok){busy=false;napi_throw_error(env,nullptr,"cannot create native work");return nullptr;}
 if(napi_queue_async_work(env,task->work)!=napi_ok){busy=false;napi_delete_async_work(env,task->work);napi_throw_error(env,nullptr,"cannot queue native work");return nullptr;}task.release();return promise;
}
napi_value Load(napi_env e,napi_callback_info info){size_t n=2;napi_value v[2];napi_get_cb_info(e,info,&n,v,nullptr,nullptr);auto t=std::make_unique<Task>();if(n<1){napi_throw_type_error(e,nullptr,"model path required");return nullptr;}t->directory=String(e,v[0]);if(n>1)napi_get_value_int32(e,v[1],&t->threads);if(t->threads<1||t->threads>8){napi_throw_range_error(e,nullptr,"threads 1..8");return nullptr;}return Queue(e,std::move(t));}
napi_value Recognize(napi_env e,napi_callback_info info){size_t n=2;napi_value v[2];napi_get_cb_info(e,info,&n,v,nullptr,nullptr);auto t=std::make_unique<Task>();t->operation=1;if(n<2||!Pcm(e,v[0],t->enroll)||!Pcm(e,v[1],t->wave)){napi_throw_type_error(e,nullptr,"finite Float32 registration/mixture PCM required");return nullptr;}return Queue(e,std::move(t));}
napi_value Unload(napi_env e,napi_callback_info){auto t=std::make_unique<Task>();t->operation=2;return Queue(e,std::move(t));}
napi_value Open(napi_env e,napi_callback_info info){size_t n=11;napi_value v[11];napi_get_cb_info(e,info,&n,v,nullptr,nullptr);auto t=std::make_unique<Task>();t->operation=3;if(n<1||!Pcm(e,v[0],t->enroll)){napi_throw_type_error(e,nullptr,"finite Float32 registration PCM required");return nullptr;}if(n>1&&Defined(e,v[1])&&(napi_get_value_double(e,v[1],&t->endpointSilenceMs)!=napi_ok||!std::isfinite(t->endpointSilenceMs)||t->endpointSilenceMs<0||(t->endpointSilenceMs>0&&(t->endpointSilenceMs<500||t->endpointSilenceMs>10000)))){napi_throw_range_error(e,nullptr,"endpointSilenceMs must be finite and nonnegative; 0 disables silence endpoints; otherwise 500..10000 ms");return nullptr;}if(n>2&&Defined(e,v[2])){double limit=0;if(napi_get_value_double(e,v[2],&limit)!=napi_ok||!std::isfinite(limit)||limit<160||limit>9007199254740991.||std::floor(limit)!=limit){napi_throw_range_error(e,nullptr,"maxUtteranceSamples must be an integer >=160");return nullptr;}t->maxUtteranceSamples=static_cast<int64_t>(limit);}
 if(n>3){napi_valuetype vt;napi_typeof(e,v[3],&vt);if(vt!=napi_undefined){bool array=false;uint32_t count=0;if(napi_is_array(e,v[3],&array)!=napi_ok||!array||napi_get_array_length(e,v[3],&count)!=napi_ok){napi_throw_type_error(e,nullptr,"hotwords must be string[]");return nullptr;}for(uint32_t i=0;i<count;++i){napi_value line;napi_valuetype type;if(napi_get_element(e,v[3],i,&line)!=napi_ok||napi_typeof(e,line,&type)!=napi_ok||type!=napi_string){napi_throw_type_error(e,nullptr,"hotword entries must be strings");return nullptr;}t->hotwords.lines.push_back(String(e,line));}}}
 if(n>4){napi_valuetype vt;napi_typeof(e,v[4],&vt);if(vt!=napi_undefined){double score=0;if(napi_get_value_double(e,v[4],&score)!=napi_ok||!std::isfinite(score)||score<0||score>5){napi_throw_range_error(e,nullptr,"hotwordsScore must be finite in 0..5");return nullptr;}t->hotwords.score=static_cast<float>(score);}}
 if(n>5){napi_valuetype vt;napi_typeof(e,v[5],&vt);if(vt!=napi_undefined){if(vt!=napi_string){napi_throw_type_error(e,nullptr,"bpeVocabPath must be a string");return nullptr;}t->hotwords.vocabPath=String(e,v[5]);}}
 if(n>6&&Defined(e,v[6])&&napi_get_value_bool(e,v[6],&t->earlyScores)!=napi_ok){napi_throw_type_error(e,nullptr,"early score boundaries must be boolean");return nullptr;}
 if(n>7 && Defined(e,v[7]) && napi_get_value_bool(e,v[7],&t->earlyPartials)!=napi_ok){napi_throw_type_error(e,nullptr,"earlyPartials must be boolean");return nullptr;}
 if(n>10&&Defined(e,v[10])&&napi_get_value_bool(e,v[10],&t->sharedPreview)!=napi_ok){napi_throw_type_error(e,nullptr,"sharedPreview must be boolean");return nullptr;}
 if(n>9&&Defined(e,v[9])){
   void* ptr=nullptr;size_t length=0;
   if(napi_get_arraybuffer_info(e,v[9],&ptr,&length)==napi_ok&&ptr&&length<=32768)
     t->cache.assign((uint8_t*)ptr,(uint8_t*)ptr+length);
 }
 if(n>8&&Defined(e,v[8])&&napi_get_value_bool(e,v[8],&t->targetEndpoints)!=napi_ok){napi_throw_type_error(e,nullptr,"targetEndpoints must be boolean");return nullptr;}return Queue(e,std::move(t));}
napi_value Accept(napi_env e,napi_callback_info info){size_t n=3;napi_value v[3];napi_get_cb_info(e,info,&n,v,nullptr,nullptr);auto t=std::make_unique<Task>();t->operation=4;
 double id=0;if(n!=3||napi_get_value_double(e,v[0],&id)!=napi_ok||!std::isfinite(id)||id<=0||std::floor(id)!=id||id>9007199254740991.||napi_get_value_bool(e,v[2],&t->final)!=napi_ok){napi_throw_type_error(e,nullptr,"accept(streamId, Float32 PCM, isFinal) required");return nullptr;}
 // Ark's typed-array reported length may describe the backing store. Pcm
 // validates the view byteLength/offset against its backing ArrayBuffer.
 if(!Pcm(e,v[1],t->wave,t->final,160000)){napi_throw_type_error(e,nullptr,"finite Float32 PCM, at most 160000 samples per accept required");return nullptr;}
 t->streamId=static_cast<int64_t>(id);return Queue(e,std::move(t));}
napi_value Close(napi_env e,napi_callback_info info){size_t n=1;napi_value v;napi_get_cb_info(e,info,&n,&v,nullptr,nullptr);auto t=std::make_unique<Task>();t->operation=5;double id=0;if(n!=1||napi_get_value_double(e,v,&id)!=napi_ok||!std::isfinite(id)||id<=0||std::floor(id)!=id||id>9007199254740991.){napi_throw_type_error(e,nullptr,"valid streamId required");return nullptr;}t->streamId=static_cast<int64_t>(id);return Queue(e,std::move(t));}
// Main-thread reads only immutable boundary metadata, never a live decoder or
// ORT session. This lane deliberately remains usable while accept is in flight.
napi_value PollScoreBoundaries(napi_env e,napi_callback_info info){
 size_t n=1;napi_value value;napi_get_cb_info(e,info,&n,&value,nullptr,nullptr);double id=0;
 if(n!=1||napi_get_value_double(e,value,&id)!=napi_ok||!std::isfinite(id)||id<=0||std::floor(id)!=id||id>9007199254740991.){napi_throw_type_error(e,nullptr,"valid streamId required");return nullptr;}
 std::deque<ScoreBoundary> boundaries;{std::lock_guard<std::mutex> lock(scoreBoundaryMutex);auto it=scoreBoundaries.find(static_cast<int64_t>(id));if(it!=scoreBoundaries.end())boundaries.swap(it->second);}
 napi_value out;napi_create_array_with_length(e,boundaries.size(),&out);for(size_t i=0;i<boundaries.size();++i){auto&b=boundaries[i];napi_value row;napi_create_object(e,&row);Number(e,row,"startSample",b.start);Number(e,row,"endSample",b.end);Number(e,row,"speechEndSample",b.speechEnd);napi_set_element(e,out,i,row);}return out;
}
napi_value PollPartials(napi_env e,napi_callback_info info){
 size_t n=1;napi_value value;napi_get_cb_info(e,info,&n,&value,nullptr,nullptr);double id=0;
 if(n!=1||napi_get_value_double(e,value,&id)!=napi_ok||!std::isfinite(id)||id<=0||std::floor(id)!=id||id>9007199254740991.){napi_throw_type_error(e,nullptr,"valid streamId required");return nullptr;}
 std::deque<v139::PartialSnapshot> snapshots;{std::lock_guard<std::mutex> lock(partialMutex);auto it=partialSnapshots.find(static_cast<int64_t>(id));if(it!=partialSnapshots.end())snapshots.swap(it->second);}
 napi_value out;napi_create_array_with_length(e,snapshots.size(),&out);for(size_t i=0;i<snapshots.size();++i){auto&x=snapshots[i];napi_value row,tt,ts;napi_create_object(e,&row);Number(e,row,"pendingTokenStart",x.pendingTokenStart);Number(e,row,"stableTokenCount",x.stableTokenCount);Number(e,row,"acceptedSamples",x.acceptedSamples);Text(e,row,"pendingText",x.pendingText);
 napi_create_array_with_length(e,x.tokenTexts.size(),&tt);napi_create_array_with_length(e,x.timestamps.size(),&ts);for(size_t j=0;j<x.tokenTexts.size();++j){napi_value v;napi_create_string_utf8(e,x.tokenTexts[j].data(),x.tokenTexts[j].size(),&v);napi_set_element(e,tt,j,v);}for(size_t j=0;j<x.timestamps.size();++j){napi_value v;napi_create_double(e,x.timestamps[j],&v);napi_set_element(e,ts,j,v);}napi_set_named_property(e,row,"tokenTexts",tt);napi_set_named_property(e,row,"timestamps",ts);napi_set_element(e,out,i,row);}return out;
}
napi_value OpenDiar(napi_env e,napi_callback_info info){size_t n=3;napi_value v[3];napi_get_cb_info(e,info,&n,v,nullptr,nullptr);auto t=std::make_unique<Task>();t->operation=6;if(n<2||!Pcm(e,v[1],t->enroll)){napi_throw_type_error(e,nullptr,"directory and registration PCM required");return nullptr;}t->directory=String(e,v[0]);if(n>2)napi_get_value_int32(e,v[2],&t->threads);if(t->threads<1||t->threads>8){napi_throw_range_error(e,nullptr,"threads 1..8");return nullptr;}return Queue(e,std::move(t));}
napi_value FeedDiar(napi_env e,napi_callback_info info){size_t n=3;napi_value v[3];napi_get_cb_info(e,info,&n,v,nullptr,nullptr);auto t=std::make_unique<Task>();t->operation=7;double id=0;if(n!=3||napi_get_value_double(e,v[0],&id)!=napi_ok||!std::isfinite(id)||id<=0||std::floor(id)!=id||id>9007199254740991.||napi_get_value_bool(e,v[2],&t->final)!=napi_ok||!Pcm(e,v[1],t->wave,true,160000)){napi_throw_type_error(e,nullptr,"valid diarization id, finite PCM and final required");return nullptr;}t->streamId=static_cast<int64_t>(id);return Queue(e,std::move(t));}
napi_value CloseDiar(napi_env e,napi_callback_info info){size_t n=1;napi_value v;napi_get_cb_info(e,info,&n,&v,nullptr,nullptr);double id=0;if(n!=1||napi_get_value_double(e,v,&id)!=napi_ok||!std::isfinite(id)||id<=0||std::floor(id)!=id||id>9007199254740991.){napi_throw_type_error(e,nullptr,"valid diarization id required");return nullptr;}auto t=std::make_unique<Task>();t->operation=8;t->streamId=static_cast<int64_t>(id);return Queue(e,std::move(t));}
napi_value Snapshot(napi_env e,napi_callback_info){auto m=ReadMemory();napi_value out;napi_create_object(e,&out);Number(e,out,"rssKiB",m.rss);Number(e,out,"anonKiB",m.anon);Number(e,out,"hwmKiB",m.hwm);return out;}
napi_value StartMonitor(napi_env e,napi_callback_info){if(monitor){napi_throw_error(e,nullptr,"memory monitor already running");return nullptr;}monitor=std::make_unique<Sampler>();return Snapshot(e,nullptr);}
napi_value StopMonitor(napi_env e,napi_callback_info){long peak=monitor?monitor->peak.load():0;monitor.reset();auto out=Snapshot(e,nullptr);Number(e,out,"sampledPeakRssKiB",std::max(peak,ReadMemory().rss));return out;}
napi_value Init(napi_env e,napi_value out){napi_property_descriptor d[]={{"openDiarization",nullptr,OpenDiar,nullptr,nullptr,nullptr,napi_default,nullptr},{"feedDiarization",nullptr,FeedDiar,nullptr,nullptr,nullptr,napi_default,nullptr},{"closeDiarization",nullptr,CloseDiar,nullptr,nullptr,nullptr,napi_default,nullptr},{"pollPartials",nullptr,PollPartials,nullptr,nullptr,nullptr,napi_default,nullptr},{"pollScoreBoundaries",nullptr,PollScoreBoundaries,nullptr,nullptr,nullptr,napi_default,nullptr},{"open",nullptr,Open,nullptr,nullptr,nullptr,napi_default,nullptr},{"openStream",nullptr,Open,nullptr,nullptr,nullptr,napi_default,nullptr},{"accept",nullptr,Accept,nullptr,nullptr,nullptr,napi_default,nullptr},{"closeStream",nullptr,Close,nullptr,nullptr,nullptr,napi_default,nullptr},{"load",nullptr,Load,nullptr,nullptr,nullptr,napi_default,nullptr},{"recognize",nullptr,Recognize,nullptr,nullptr,nullptr,napi_default,nullptr},{"unload",nullptr,Unload,nullptr,nullptr,nullptr,napi_default,nullptr},{"memory",nullptr,Snapshot,nullptr,nullptr,nullptr,napi_default,nullptr},{"startMemoryMonitor",nullptr,StartMonitor,nullptr,nullptr,nullptr,napi_default,nullptr},{"stopMemoryMonitor",nullptr,StopMonitor,nullptr,nullptr,nullptr,napi_default,nullptr}};napi_define_properties(e,out,sizeof(d)/sizeof(d[0]),d);return out;}
napi_module module={1,0,nullptr,Init,"v139",nullptr,{0}};
}
extern "C" __attribute__((constructor)) void RegisterV139(){napi_module_register(&module);}
