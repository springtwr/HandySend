// GallerySelectOptionsTest：图库「发送原图」开关能力配置用例
// 覆盖 API 23/24/26 与开关开/关组合下的能力声明、首选兼容模式与选择器原图勾选框显示。
import { describe, it, expect } from '@ohos/hypium'
import { deviceInfo } from '@kit.BasicServicesKit'
import { photoAccessHelper } from '@kit.MediaLibraryKit'
import { applyGalleryCompatibleOptions } from '../../../../main/ets/utils/GallerySelectOptions'

// 按指定 API 版本与开关构造选择器选项
function buildOptions(sdkApiVersion: number, sendOriginal: boolean): photoAccessHelper.PhotoSelectOptions {
  let options = new photoAccessHelper.PhotoSelectOptions();
  applyGalleryCompatibleOptions(options, {
    sdkApiVersion: sdkApiVersion,
    sendOriginal: sendOriginal
  });
  return options;
}

export default function GallerySelectOptionsTest() {
  describe('GallerySelectOptionsTest', () => {

    it('api23_original_button_follows_switch_without_capability', 0, () => {
      let on: photoAccessHelper.PhotoSelectOptions = buildOptions(23, true);
      expect(on.isOriginalSupported).assertTrue();
      expect(on.assetCompatibleCapability === undefined).assertTrue();
      expect(on.preferredCompatibleMode === undefined).assertTrue();

      let off: photoAccessHelper.PhotoSelectOptions = buildOptions(23, false);
      expect(off.isOriginalSupported).assertFalse();
      expect(off.assetCompatibleCapability === undefined).assertTrue();
      expect(off.preferredCompatibleMode === undefined).assertTrue();
    })

    it('api24_declares_high_resolution_only_and_hides_selector_checkbox', 0, () => {
      if (deviceInfo.sdkApiVersion < 24) {
        return;
      }
      let on: photoAccessHelper.PhotoSelectOptions = buildOptions(24, true);
      expect(on.isOriginalSupported).assertFalse();
      let onCap: photoAccessHelper.AssetCompatibleCapability | undefined = on.assetCompatibleCapability;
      expect(onCap !== undefined).assertTrue();
      if (onCap !== undefined) {
        expect(onCap.supportedHighResolution).assertTrue();
        expect(onCap.supportedMimeType === undefined).assertTrue();
      }
      expect(on.preferredCompatibleMode === undefined).assertTrue();

      let off: photoAccessHelper.PhotoSelectOptions = buildOptions(24, false);
      expect(off.isOriginalSupported).assertFalse();
      let offCap: photoAccessHelper.AssetCompatibleCapability | undefined = off.assetCompatibleCapability;
      expect(offCap !== undefined).assertTrue();
      if (offCap !== undefined) {
        expect(offCap.supportedHighResolution).assertFalse();
        expect(offCap.supportedMimeType === undefined).assertTrue();
      }
      expect(off.preferredCompatibleMode === undefined).assertTrue();
    })

    it('api26_original_declares_heic_current', 0, () => {
      if (deviceInfo.sdkApiVersion < 26) {
        return;
      }
      let options: photoAccessHelper.PhotoSelectOptions = buildOptions(26, true);
      expect(options.isOriginalSupported).assertFalse();
      let cap: photoAccessHelper.AssetCompatibleCapability | undefined = options.assetCompatibleCapability;
      expect(cap !== undefined).assertTrue();
      if (cap !== undefined) {
        expect(cap.supportedHighResolution).assertTrue();
        let mimes: Array<string> | undefined = cap.supportedMimeType;
        expect(mimes !== undefined).assertTrue();
        if (mimes !== undefined) {
          expect(mimes.length).assertEqual(1);
          expect(mimes[0]).assertEqual('image/heic');
        }
      }
      expect(options.preferredCompatibleMode).assertEqual(photoAccessHelper.PreferredCompatibleMode.CURRENT);
    })

    it('api26_non_original_declares_jpeg_default', 0, () => {
      if (deviceInfo.sdkApiVersion < 26) {
        return;
      }
      let options: photoAccessHelper.PhotoSelectOptions = buildOptions(26, false);
      expect(options.isOriginalSupported).assertFalse();
      let cap: photoAccessHelper.AssetCompatibleCapability | undefined = options.assetCompatibleCapability;
      expect(cap !== undefined).assertTrue();
      if (cap !== undefined) {
        expect(cap.supportedHighResolution).assertFalse();
        let mimes: Array<string> | undefined = cap.supportedMimeType;
        expect(mimes !== undefined).assertTrue();
        if (mimes !== undefined) {
          expect(mimes.length).assertEqual(1);
          expect(mimes[0]).assertEqual('image/jpeg');
        }
      }
      expect(options.preferredCompatibleMode).assertEqual(photoAccessHelper.PreferredCompatibleMode.DEFAULT);
    })
  })
}
