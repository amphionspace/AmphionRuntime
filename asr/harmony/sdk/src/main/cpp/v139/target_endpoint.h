#pragma once
#include <cmath>
#include <deque>
#include <vector>
#include <algorithm>
#include <cstdint>
namespace v139 {
// Identity uncertainty breaks contiguous absence evidence. It is never silence.
class TargetEndpointTracker {
  int slot=-1;
  int64_t absentSince=-1;
public:
  bool active=false;
  int64_t speechEnd=0;
  bool Observe(int64_t begin,float target,int selectedSlot,float similarity,int64_t silenceSamples) {
    const int64_t end=begin+160;
    if(selectedSlot<0 || !std::isfinite(similarity)) {slot=-1;absentSince=-1;return false;}
    if(slot!=selectedSlot) {slot=selectedSlot;absentSince=-1;}
    if(target>.5f) {active=true;speechEnd=end;absentSince=-1;return false;}
    if(!active || silenceSamples<=0)return false;
    if(absentSince<0)absentSince=begin;
    if(end-absentSince<silenceSamples)return false;
    active=false;absentSince=-1;return true;
  }
};
// Align the 10 ms speaker evidence to the decoded 40 ms clock. Never
// count time spent waiting in the native queue as decoder silence.
class TargetEndpointAssist {
  struct Frame { int64_t end; float target,other,similarity; int slot; };
  std::deque<Frame> ahead, recent;
  std::vector<int64_t> previous;
  int64_t changed=0,lastTarget=0;
  bool observedTarget=false;
  float peak=-2;
  int slot=-1;
public:
  void Push(int64_t end,float target,float other,float similarity,int selected) {
    ahead.push_back({end,target,other,similarity,selected});
  }
  void Reset(int64_t end) {
    recent.clear(); previous.clear(); changed=end; peak=-2; slot=-1; observedTarget=false; lastTarget=end;
    while(!ahead.empty() && ahead.front().end<=end)ahead.pop_front();
  }
  int64_t SpeechEnd()const{return lastTarget;}
  const char* Check(int64_t now,const std::vector<int64_t>& text,int64_t minimum) {
    while(!ahead.empty() && ahead.front().end<=now) {
      Frame f=ahead.front();ahead.pop_front();
      if(slot!=f.slot || !std::isfinite(f.similarity)) {
        recent.clear();peak=-2;slot=f.slot;observedTarget=false;lastTarget=f.end;
      }
      if(slot<0 || !std::isfinite(f.similarity))continue;
      if(f.target>.5f){observedTarget=true;lastTarget=f.end;}
      if(f.target>.5f && f.other<.5f)peak=std::max(peak,f.similarity);
      recent.push_back(f);
      if(recent.size()>60)recent.pop_front();
    }
    if(previous!=text){previous=text;changed=now;}
    if(!observedTarget || text.empty() || recent.size()!=60 || recent.back().end!=now ||
       now-changed<minimum || minimum<=0)return nullptr;
    int active=0,other=0,drop=0;
    for(const auto& f:recent){
      active+=f.target>.5f;
      other+=f.other>.5f;
      drop+=peak-f.similarity>=.12f;
    }
    // Preserve resumed speech and sustained overlap.
    if(recent.back().target>.5f)return nullptr;
    if(now-changed>=12800 && other>=48 && drop>=48 && active<=18)
      return "target-speaker-change";
    if(now-changed>=19200 && active<=6)return "target-stable";
    return nullptr;
  }
};
} // namespace v139
