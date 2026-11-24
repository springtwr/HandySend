import { describe, it, expect } from '@ohos/hypium'
import {
  LIVE_PHOTO_TARGET_GOOGLE,
  LIVE_PHOTO_TARGET_OPENHARMONY,
  LIVE_PHOTO_TARGET_OPPO,
  LIVE_PHOTO_TARGET_VIVO,
  LivePhotoPairEntry,
  dualFileCompanionVideoIndexes,
  isLivePhotoImageFile,
  isLivePhotoVideoFile,
  livePhotoPairKey,
  resolveMtaLivePhotoTarget
} from '../../../../main/ets/model/livephoto/LivePhotoTypes'

// 动态照片目标格式与双文件配对纯函数测试。
export default function livePhotoTargetTest(): void {
  describe('LivePhotoTarget', () => {
    it('mta_auto_maps_honor_to_openharmony', 0, () => {
      expect(resolveMtaLivePhotoTarget(140)).assertEqual(LIVE_PHOTO_TARGET_OPENHARMONY);
      expect(resolveMtaLivePhotoTarget(149)).assertEqual(LIVE_PHOTO_TARGET_OPENHARMONY);
    })

    it('mta_auto_maps_brands', 0, () => {
      expect(resolveMtaLivePhotoTarget(30)).assertEqual(LIVE_PHOTO_TARGET_GOOGLE);
      expect(resolveMtaLivePhotoTarget(10)).assertEqual(LIVE_PHOTO_TARGET_OPPO);
      expect(resolveMtaLivePhotoTarget(11)).assertEqual(LIVE_PHOTO_TARGET_OPPO);
      expect(resolveMtaLivePhotoTarget(42)).assertEqual(LIVE_PHOTO_TARGET_OPPO);
      expect(resolveMtaLivePhotoTarget(20)).assertEqual(LIVE_PHOTO_TARGET_VIVO);
      expect(resolveMtaLivePhotoTarget(-1)).assertEqual(LIVE_PHOTO_TARGET_GOOGLE);
    })

    it('detects_dual_file_extensions', 0, () => {
      expect(isLivePhotoImageFile('IMG_0001.HEIC')).assertTrue();
      expect(isLivePhotoImageFile('IMG_0001.jpg')).assertTrue();
      expect(isLivePhotoImageFile('IMG_0001.mp4')).assertFalse();
      expect(isLivePhotoVideoFile('IMG_0001.MOV')).assertTrue();
      expect(isLivePhotoVideoFile('IMG_0001.mp4')).assertTrue();
      expect(isLivePhotoVideoFile('IMG_0001.heic')).assertFalse();
    })

    it('pairs_same_directory_and_stem', 0, () => {
      let imageKey: string = livePhotoPairKey('/data/IMG_0001.HEIC', 'IMG_0001.HEIC');
      let videoKey: string = livePhotoPairKey('/data/IMG_0001.MOV', 'IMG_0001.MOV');
      expect(imageKey).assertEqual(videoKey);
      expect(imageKey).assertEqual('/data/img_0001');
      expect(imageKey === livePhotoPairKey('/other/IMG_0001.MOV', 'IMG_0001.MOV')).assertFalse();
      expect(livePhotoPairKey('file://docs/a/IMG_0001.jpg?x=1', 'IMG_0001.jpg'))
        .assertEqual(livePhotoPairKey('file://docs/a/IMG_0001.mp4', 'IMG_0001.mp4'));
    })

    it('drops_only_paired_companion_videos', 0, () => {
      let entries: Array<LivePhotoPairEntry> = [
        { location: '/data/IMG_0001.HEIC', fileName: 'IMG_0001.HEIC', isImage: true, isVideo: false },
        { location: '/data/IMG_0001.MOV', fileName: 'IMG_0001.MOV', isImage: false, isVideo: true },
        { location: '/data/IMG_0002.MOV', fileName: 'IMG_0002.MOV', isImage: false, isVideo: true }
      ];
      let dropped: Array<number> = dualFileCompanionVideoIndexes(entries);
      expect(dropped.length).assertEqual(1);
      expect(dropped[0]).assertEqual(1);
    })
  })
}
