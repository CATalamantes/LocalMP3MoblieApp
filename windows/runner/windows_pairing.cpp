#include "windows_pairing.h"
#include <flutter/standard_method_codec.h>
#include <sstream>
#include <winrt/Windows.Devices.Bluetooth.h>
#include <winrt/Windows.Devices.Enumeration.h>
#include <winrt/Windows.Foundation.h>

namespace {
using namespace winrt::Windows::Devices::Enumeration;
using Result = flutter::MethodResult<flutter::EncodableValue>;
winrt::fire_and_forget Pair(uint64_t address, std::shared_ptr<Result> reply,
                            std::shared_ptr<std::atomic_bool> alive) {
  winrt::apartment_context caller;
  std::string error;
  int status = -1;
  try {
    auto device = co_await winrt::Windows::Devices::Bluetooth::
        BluetoothLEDevice::FromBluetoothAddressAsync(address);
    if (!device) {
      error = "device_not_available";
    } else {
      auto result = co_await device.DeviceInformation().Pairing().PairAsync(
          DevicePairingProtectionLevel::EncryptionAndAuthentication);
      status = static_cast<int>(result.Status());
      if (result.Status() != DevicePairingResultStatus::Paired &&
          result.Status() != DevicePairingResultStatus::AlreadyPaired) {
        error = "pairing_status_" + std::to_string(status);
      }
      // AlreadyPaired is not proof of sufficient security: the subsequent
      // BlueZ secure GATT permissions still enforce authenticated SC.
      if (result.Status() == DevicePairingResultStatus::Paired &&
          result.ProtectionLevelUsed() !=
              DevicePairingProtectionLevel::EncryptionAndAuthentication) {
        error = "insufficient_pairing_protection";
      }
    }
  } catch (const winrt::hresult_error &e) {
    std::ostringstream code;
    code << "winrt_0x" << std::hex << static_cast<uint32_t>(e.code().value);
    error = code.str();
  } catch (...) {
    error = "native_pairing_failed";
  }
  co_await caller;
  if (!*alive)
    co_return;
  if (!error.empty())
    reply->Error(error,
                 "Authenticated Windows Bluetooth pairing did not complete.");
  else
    reply->Success(flutter::EncodableValue(status));
}
} // namespace
WindowsPairing::WindowsPairing(flutter::BinaryMessenger *messenger)
    : alive_(std::make_shared<std::atomic_bool>(true)) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "cta2000/windows_pairing",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([alive = alive_](const auto &call,
                                                  auto result) {
    if (call.method_name() != "pair") {
      result->NotImplemented();
      return;
    }
    int64_t address = 0;
    if (call.arguments()) {
      if (const auto *wide = std::get_if<int64_t>(call.arguments()))
        address = *wide;
      else if (const auto *narrow = std::get_if<int32_t>(call.arguments()))
        address = *narrow;
    }
    if (address <= 0 || static_cast<uint64_t>(address) > 0xffffffffffffULL) {
      result->Error("invalid_address",
                    "Select a BLE device discovered by this application.");
      return;
    }
    Pair(static_cast<uint64_t>(address),
         std::shared_ptr<Result>(std::move(result)), alive);
  });
}
WindowsPairing::~WindowsPairing() {
  *alive_ = false;
  channel_->SetMethodCallHandler(nullptr);
}
