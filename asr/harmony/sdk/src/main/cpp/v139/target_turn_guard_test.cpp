#include "target_turn_guard.h"
#include <iostream>
#include <stdexcept>
#include <string>

using phone::TargetTurnGuard;
using phone::TurnGroup;
using Mask = TargetTurnGuard::Mask;
using Frames = std::vector<int64_t>;
using Groups = std::vector<TurnGroup>;

static void expect(bool ok, const char* name) {
  if (!ok) throw std::runtime_error(name);
}
static TurnGroup part(int n, double cosine) {
  return {n*5, n*5+5, cosine, cosine, cosine, cosine, .7, .96, .02};
}
static Frames frames(int n) {
  Frames x;
  for (int i=0; i<5*n; ++i) x.push_back(i*5);
  return x;
}
static void pause(Frames& f, Groups& g, int n) {
  g[n].previous=.08;
  for (size_t i=g[n].begin; i<f.size(); ++i) f[i]+=15;
}

int main() {
  TargetTurnGuard guard;
  auto t=frames(2);
  const Groups owner{part(0,.78),part(1,.76)}, weak{part(0,.20),part(1,.25)};
  auto decide=[&](const Frames& f, const Groups& g, double c=.25, bool retry=false){
    return guard.exclusions(f,g,c,c,retry,.52);
  };
  expect(decide(t,weak).empty(), "unconfirmed session");
  decide(t,owner,.75,true);
  expect(decide(t,weak).empty(), "retry must not calibrate");
  decide(frames(3),owner,.75);
  expect(decide(t,weak).empty(), "trimmed turn must not calibrate");
  expect(decide(t,owner,.76).empty(), "clean target");
  expect(decide(t,weak)==Mask(10,1), "other voice in owner slot");
  expect(decide(t,weak,.24,true)==Mask(10,1), "retry uses same evidence");
  expect(decide(t,weak,.7).empty(), "strong pooled voice");
  expect(decide(t,owner).empty(), "strong local voice");
  expect(decide(frames(1),{weak[0]}).empty(), "single group");
  Frames shortReply{0,1,2,3,4,90,91,92,93,94};
  expect(decide(shortReply,weak).empty(), "pause is not speech coverage");
  auto overlap=weak; overlap[1].otherActivity=.8;
  expect(decide(t,overlap).empty(), "sustained overlap");
  auto uncertain=weak; uncertain[0].targetActivity=.1;
  expect(decide(t,uncertain).empty(), "unreliable slot");
  auto mixed=Groups{weak[0],weak[1],part(2,.75)};
  auto f=frames(3);
  expect(decide(f,mixed,.7).empty(), "no speaker boundary");
  pause(f,mixed,2);
  auto prefix=decide(f,mixed,.7);
  Mask wanted(15); std::fill_n(wanted.begin(),10,1);
  expect(prefix==wanted, "preserve owner suffix");
  mixed[2].previous=.52;
  expect(decide(f,mixed,.7).empty(), "pause without change of voice");
  mixed={part(0,.72),part(1,.22),part(2,.23)};
  f=frames(3); pause(f,mixed,1);
  wanted.assign(15,1); std::fill_n(wanted.begin(),5,0);
  expect(decide(f,mixed,.64)==wanted, "preserve owner prefix");
  mixed.push_back(part(3,.8)); f=frames(4);
  pause(f,mixed,1); pause(f,mixed,3); wanted.resize(20);
  expect(decide(f,mixed,.67)==wanted, "owner returns after other speaker");
  auto ids=frames(4); std::vector<double> times;
  for (auto id:ids) times.push_back(.04*id);
  const auto original=times;
  auto removed=TargetTurnGuard::compact(prefix,5,ids,times);
  expect(removed==10 && ids[4]==20 && ids[5]==75 && times[4]==original[4] &&
         times[5]==original[15] && times[9]==original[19],
         "keep frozen prefix and original timestamps");
  auto separate=weak; f=t; pause(f,separate,1);
  expect(decide(f,separate).empty(), "separate short weak turns");
  expect(TargetTurnGuard{}.exclusions(t,weak,.22,.20,false,.52).empty(), "no cross-stream state");
  std::cout<<"PASS target turn guard"<<std::endl;
}
