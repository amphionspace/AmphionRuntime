#pragma once
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <vector>

namespace phone {

// All similarities use the existing CAM++ pass. Frame offsets are in 40 ms units.
struct TurnGroup {
  int begin, end;
  double pool, word, context, slot, previous, targetActivity, otherActivity;
  double strongest() const { return std::max({pool, word, context, slot}); }
  bool matchesOwner() const { return pool >= .55 && context >= .55; }
};

// One instance per stream. Never learn a new voice from a predicted slot.
class TargetTurnGuard {
  double reference = 0;
  static constexpr double kReliable = .60;
  static constexpr double kMaxWeak = .45;
  static constexpr double kMinDrop = .30;
  static constexpr int kMinCoverage = 40;  // 1.6 s of supported emissions

  static bool supported(const std::vector<int64_t>& frames, int begin, int end) {
    int coverage = 0;
    for (int i = begin + 1; i < end; ++i)
      coverage += std::min<int64_t>(8, frames[i] - frames[i - 1]);
    return coverage >= kMinCoverage;
  }

 public:
  using Mask = std::vector<unsigned char>;
  // An empty mask preserves the original decision, including any tail cut.
  Mask exclusions(const std::vector<int64_t>& frames, const std::vector<TurnGroup>& groups,
                  double joined, double mean, bool retry, double gapSeconds) {
    if (groups.size() < 2) return {};
    const int end = groups.back().end;
    if (!supported(frames, 0, end)) return {};
    // Calibrate once from a previously accepted, untrimmed, clean turn.
    // Low-confidence enrollment and retry candidates never set the reference.
    if (!reference) {
      if (!retry && end == static_cast<int>(frames.size()) &&
          std::min(joined, mean) >= kReliable &&
          std::all_of(groups.begin(), groups.end(), [](const auto& g) {
            return g.strongest() >= kMaxWeak;
          }) &&
          std::count_if(groups.begin(), groups.end(), [](const auto& g) {
            return g.matchesOwner() && g.targetActivity >= .8 && g.otherActivity < .2;
          }) >= 2) reference = std::min(joined, mean);
      return {};
    }
    const double weak = std::min(kMaxWeak, reference - kMinDrop);
    const auto boundary = [&](size_t i) {
      const int j = groups[i].begin;
      return (frames[j] - frames[j - 1]) * .04 >= gapSeconds &&
             groups[i].previous < .30;
    };
    Mask mask;
    for (size_t i = 0; i < groups.size();) {
      if (!(groups[i].strongest() < weak)) { ++i; continue; }
      const size_t first = i;
      double target = 0, other = 0;
      while (i < groups.size() && groups[i].strongest() < weak) {
        // A second change of voice inside a weak run may be a short reply.
        if (i != first && boundary(i)) break;
        const auto& g = groups[i++];
        target += (g.end - g.begin) * g.targetActivity;
        other += (g.end - g.begin) * g.otherActivity;
      }
      const int a = groups[first].begin, b = groups[i - 1].end;
      if (i - first < 2 || !supported(frames, a, b) ||
          target < .60 * (b - a) || other >= .15 * (b - a)) continue;
      // Whole turns need agreement from both pooled views. For mixed turns,
      // require a pause, a change of voice and positive evidence on each
      // adjacent owner side. Never cut at a low score alone.
      if (a == 0 && b == end && std::max(joined, mean) >= weak) continue;
      if (a > 0 && !(boundary(first) && groups[first - 1].matchesOwner())) continue;
      if (b < end && !(boundary(i) && groups[i].matchesOwner())) continue;
      if (mask.empty()) mask.resize(end);
      std::fill(mask.begin() + a, mask.begin() + b, 1);
    }
    return mask;
  }

  // Compact only the still-unpublished suffix. Keep original acoustic time.
  static size_t compact(const Mask& mask, size_t offset, std::vector<int64_t>& ids,
                        std::vector<double>& times) {
    size_t write = offset;
    for (size_t i = 0; i < mask.size(); ++i) {
      if (mask[i]) continue;
      ids[write] = ids[offset + i];
      times[write++] = times[offset + i];
    }
    return mask.size() - (write - offset);
  }
};
}  // namespace phone
