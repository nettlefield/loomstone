#pragma once

#include "log/log.hpp"
#include "util_string.hpp"

#include <chrono>
#include <cstdint>
#include <cstdio>

namespace dxmt {

/**
 * \brief Frame pace report for the log
 *
 * Counts presented frames and writes one line every ten seconds: the
 * average rate, the longest frame, how many frames took more than twice
 * the average, and what the presenter paces against. A picture that
 * stutters at a fair average rate shows in the longest frame.
 *
 * Called from the thread that presents; not thread-safe.
 */
class FramePaceLog {
  using clock = std::chrono::steady_clock;

public:
  /**
   * \param [in] sync_interval The sync interval of this present
   * \param [in] pace_rate Refresh rate the presenter paces against, 0 if none
   */
  void
  frame(uint32_t sync_interval, double pace_rate) {
    auto now = clock::now();
    if (!frames_) {
      start(now);
      frames_ = 1;
      return;
    }

    double seconds = std::chrono::duration<double>(now - last_).count();
    last_ = now;

    // A hidden or suspended window is not a slow frame.
    if (seconds > kPause) {
      start(now);
      frames_ = 1;
      return;
    }

    frames_++;
    if (seconds > longest_)
      longest_ = seconds;
    if (count_ < kMaxSamples)
      samples_[count_++] = float(seconds);

    double window = std::chrono::duration<double>(now - begin_).count();
    if (window < kWindow)
      return;

    double average = window / double(frames_ - 1);
    uint32_t slow = 0;
    for (uint32_t i = 0; i < count_; i++)
      slow += samples_[i] > 2.0 * average;

    char line[160];
    std::snprintf(line, sizeof(line),
                  "Frame pace: %.1f fps over %.0f s, longest frame %.1f ms, %u slow, sync interval %u, paced at ",
                  1.0 / average, window, longest_ * 1000.0, slow, sync_interval);
    Logger::info(str::format(line, pace_rate > 0.0 && pace_rate < kNoRate ? str::format(pace_rate, " Hz") : "none"));

    start(now);
    frames_ = 1;
  }

private:
  static constexpr double kWindow = 10.0;
  static constexpr double kPause = 1.0;
  static constexpr double kNoRate = 100000.0;
  static constexpr uint32_t kMaxSamples = 8192;

  void
  start(clock::time_point now) {
    begin_ = now;
    last_ = now;
    longest_ = 0.0;
    count_ = 0;
  }

  clock::time_point begin_{};
  clock::time_point last_{};
  double longest_ = 0.0;
  uint64_t frames_ = 0;
  uint32_t count_ = 0;
  float samples_[kMaxSamples];
};

} // namespace dxmt
