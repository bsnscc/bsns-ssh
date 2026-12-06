#include "compressor.h"
#include <atomic>
#include <iostream>
#include <thread>
#include <vector>

int main() {
  std::atomic<bool> start{false};
  std::atomic<int> failures{0};
  std::vector<std::thread> workers;
  for (int worker = 0; worker < 8; ++worker) {
    workers.emplace_back([&, worker] {
      const std::string payload(65536 + worker * 997, 'A' + worker);
      while (!start.load()) std::this_thread::yield();
      for (int i = 0; i < 300; ++i) {
        try {
          auto &compressor = Network::get_compressor();
          auto encoded = compressor.compress_str(payload);
          if (compressor.uncompress_str(encoded) != payload) ++failures;
        } catch (...) { ++failures; }
      }
    });
  }
  start = true;
  for (auto &worker : workers) worker.join();
  std::cout << "Concurrent compression failures: " << failures << '\n';
  return failures == 0 ? 0 : 1;
}
