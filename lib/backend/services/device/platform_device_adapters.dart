import 'device_contracts.dart';

abstract interface class PlatformDeviceAdapters {
  DeviceTransport get wifi;
  DeviceTransport get ble;
  DeviceDiscoveryAdapter get discovery;
  BondingProvisioningAdapter get bonding;
  IdentityAuthorizationVerifier get verifier;
  Future<List<Uri>> discoverWifi();
  Future<void> probeWifi(Uri endpoint);
  Future<void> close();
}
