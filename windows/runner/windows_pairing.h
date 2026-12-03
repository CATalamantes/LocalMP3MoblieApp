#pragma once
#include <atomic>
#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <memory>

// Only supplies the authenticated OS pairing operation absent from the BLE
// package. Scanning, GATT and cryptography remain in their existing providers.
class WindowsPairing {
public:
  explicit WindowsPairing(flutter::BinaryMessenger *messenger);
  ~WindowsPairing();

private:
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::shared_ptr<std::atomic_bool> alive_;
};
