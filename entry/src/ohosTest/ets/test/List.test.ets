// Instrument Test 测试入口：挂载全部 ohosTest 套件
// 各子模块的测试套件在此注册（含自 entry/src/test/（Local Test）迁移的套件）

// ── NativeBridge .so 函数测试 ──
import ServerNativeTest from './native/ServerNativeTest.test'
import DiscoveryNativeTest from './native/DiscoveryNativeTest.test'
import SendNativeTest from './native/SendNativeTest.test'
import SecurityNativeTest from './native/SecurityNativeTest.test'
import UtilityNativeTest from './native/UtilityNativeTest.test'
import VersionNativeTest from './native/VersionNativeTest.test'
import LoopbackNativeTest from './native/LoopbackNativeTest.test'
import LoopbackTransferTest from './native/LoopbackTransferTest.test'

// ── NativeTypes 事件解析测试 ──
import NativeEventParseTest from './parsing/NativeEventParseTest.test'

// ── Repository 业务逻辑测试 ──
import ServerRepositoryTest from './repository/ServerRepositoryTest.test'
import DiscoveryRepositoryTest from './repository/DiscoveryRepositoryTest.test'
import SendRepositoryTest from './repository/SendRepositoryTest.test'
import WebShareRepositoryTest from './repository/WebShareRepositoryTest.test'
import ProgressLogicTest from './repository/ProgressLogicTest.test'
import ReceiveBehaviorTest from './repository/ReceiveBehaviorTest.test'
import ReceiveTargetsTest from './repository/ReceiveTargetsTest.test'
import ReceiveTargetPrepOrderTest from './service/ReceiveTargetPrepOrderTest.test'
import FolderScanTest from './service/FolderScanTest.test'
import SendFolderStagingTest from './service/SendFolderStagingTest.test'
import ReceiveSessionNameTest from './service/ReceiveSessionNameTest.test'
import ReceiveInterruptedCleanupTest from './repository/ReceiveInterruptedCleanupTest.test'
import ProtocolToggleSettingsTest from './repository/ProtocolToggleSettingsTest.test'
import SendOriginalSettingsTest from './repository/SendOriginalSettingsTest.test'

// ── model/ 迁移测试（原 Local Test）──
import BreakpointsTest from './model/BreakpointsTest.test'
import TypographyTest from './model/TypographyTest.test'
import PopupLayoutTest from './model/PopupLayoutTest.test'
import SendPageLayoutTest from './model/SendPageLayoutTest.test'
import DeviceIdentityTest from './model/DeviceIdentityTest.test'
import SendDeviceGroupingTest from './model/SendDeviceGroupingTest.test'
import SendTextPreparationTest from './model/SendTextPreparationTest.test'
import MtaProtocolModelsTest from './model/MtaProtocolModelsTest.test'
import MtaDiscoveryGuardTest from './model/MtaDiscoveryGuardTest.test'
import MtaAutoAcceptTest from './model/MtaAutoAcceptTest.test'
import SessionArchiveRulesTest from './model/SessionArchiveRulesTest.test'
import ReceivedPathTest from './model/ReceivedPathTest.test'
import SendFolderPathTest from './model/SendFolderPathTest.test'
import FolderSummaryTest from './model/FolderSummaryTest.test'
import SendProgressTest from './model/SendProgressTest.test'
import DragDropParserTest from './model/DragDropParserTest.test'
import HistorySegmentsTest from './model/HistorySegmentsTest.test'
import WebAddressTest from './model/WebAddressTest.test'
import WebShareLayoutTest from './model/WebShareLayoutTest.test'
import PortalSiteTest from './model/PortalSiteTest.test'
import WebSettingsTest from './model/WebSettingsTest.test'
import ServerRunConfigTest from './model/ServerRunConfigTest.test'
import ShareInboxTest from './model/ShareInboxTest.test'
import LivePhotoTargetTest from './model/LivePhotoTargetTest.test'

// ── utils/ 迁移测试（原 Local Test）──
import MimeUtilsTest from './utils/MimeUtilsTest.test'
import FileTypeIconUtilTest from './utils/FileTypeIconUtilTest.test'
import FormatUtilTest from './utils/FormatUtilTest.test'
import IPValidatorTest from './utils/IPValidatorTest.test'
import EventBusTest from './utils/EventBusTest.test'
import ThemeModeUtilTest from './utils/ThemeModeUtilTest.test'
import NetworkPresentationTest from './utils/NetworkPresentationTest.test'
import NetworkInterfaceRulesTest from './utils/NetworkInterfaceRulesTest.test'
import NetworkInterfaceSelectionTest from './utils/NetworkInterfaceSelectionTest.test'
import SpeedEstimatorTest from './utils/SpeedEstimatorTest.test'
import MtaProgressUtilTest from './utils/MtaProgressUtilTest.test'
import LargeTransferUtilTest from './utils/LargeTransferUtilTest.test'
import StorageCheckTest from './utils/StorageCheckTest.test'
import ProgressLogThrottleTest from './utils/ProgressLogThrottleTest.test'
import PreferencesUtilTest from './utils/PreferencesUtilTest.test'
import FingerprintIconsTest from './utils/FingerprintIconsTest.test'
import FilePreviewPolicyTest from './utils/FilePreviewPolicyTest.test'
import FileLocationUtilTest from './utils/FileLocationUtilTest.test'
import FolderSelectionTest from './utils/FolderSelectionTest.test'
import GallerySelectOptionsTest from './utils/GallerySelectOptionsTest.test'
import TransferLimitsTest from './utils/TransferLimitsTest.test'
import GallerySavePolicyTest from './utils/GallerySavePolicyTest.test'
import TextAlignUtilTest from './utils/TextAlignUtilTest.test'
import WebAccessCodeTest from './utils/WebAccessCodeTest.test'
import LogFileFormatTest from './utils/LogFileFormatTest.test'
import DebugLogBudgetTest from './utils/DebugLogBudgetTest.test'
import LogRedactionTest from './utils/LogRedactionTest.test'

// ── views/ 测试 ──
import SessionStatusBadgeTest from './views/SessionStatusBadgeTest.test'
import SessionErrorReasonTest from './views/SessionErrorReasonTest.test'
import NoticeBannerTest from './views/NoticeBannerTest.test'

// ── service/ 迁移测试（原 Local Test）──
import SendLogicTest from './service/SendLogicTest.test'
import ReceiveLogicTest from './service/ReceiveLogicTest.test'
import FavoritesServiceTest from './service/FavoritesServiceTest.test'
import ReceiveHistoryServiceTest from './service/ReceiveHistoryServiceTest.test'
import MtaSendProtocolTest from './service/MtaSendProtocolTest.test'
import MtaProtocolTest from './service/MtaProtocolTest.test'
import MtaMainFlowTest from './service/MtaMainFlowTest.test'
import MtaToggleGateTest from './service/MtaToggleGateTest.test'
import PermissionGuideTest from './service/PermissionGuideTest.test'
import ActiveSessionFilterTest from './service/ActiveSessionFilterTest.test'
import MtaSendLogFilterTest from './service/MtaSendLogFilterTest.test'
import LogLevelsTest from './service/LogLevelsTest.test'
import LogFormatTest from './service/LogFormatTest.test'
import LogChannelTest from './service/LogChannelTest.test'
import MtaCryptoTest from './service/MtaCryptoTest.test'
import TransferSessionRegistryTest from './service/TransferSessionRegistryTest.test'
import ChecksumPrepProgressTest from './service/ChecksumPrepProgressTest.test'
import ChecksumBatchTest from './service/ChecksumBatchTest.test'
import SessionHistoryStoreTest from './service/SessionHistoryStoreTest.test'
import SessionDraftStoreTest from './service/SessionDraftStoreTest.test'
import SessionRecoveryServiceTest from './service/SessionRecoveryServiceTest.test'
import TempWorkspaceSweepTest from './service/TempWorkspaceSweepTest.test'
import CacheCleanupServiceTest from './service/CacheCleanupServiceTest.test'
import RegistriesTest from './service/RegistriesTest.test'
import AdaptersTest from './service/AdaptersTest.test'
import GallerySaveNameTest from './service/GallerySaveNameTest.test'
import GallerySaveLivePhotoTest from './service/GallerySaveLivePhotoTest.test'
import SendSessionRegistrationTest from './service/SendSessionRegistrationTest.test'
import SendDiagnosticsTest from './service/SendDiagnosticsTest.test'
import PendingNavigationTest from './service/PendingNavigationTest.test'
import TransferCenterTest from './viewmodel/TransferCenterTest.test'
import AccessibilitySummaryTest from './viewmodel/AccessibilitySummaryTest.test'
import SessionDetailTest from './viewmodel/SessionDetailTest.test'
import MainTabPromptTest from './viewmodel/MainTabPromptTest.test'
import ReceiveHistoryItemTest from './viewmodel/ReceiveHistoryItemTest.test'
import ReceiveHistorySelectionTest from './viewmodel/ReceiveHistorySelectionTest.test'
import PendingConfirmTest from './service/PendingConfirmTest.test'
import SendPageTest from './viewmodel/SendPageTest.test'
import SendFailureCardViewModelTest from './viewmodel/SendFailureCardViewModelTest.test'
import DeviceItemViewModelTest from './viewmodel/DeviceItemViewModelTest.test'
import ShareLinkViewModelTest from './viewmodel/ShareLinkViewModelTest.test'
import BackgroundAggregateTest from './service/BackgroundAggregateTest.test'
import AdapterExtensibilityTest from './service/AdapterExtensibilityTest.test'
import NetworkSettingsViewModelTest from './viewmodel/NetworkSettingsViewModelTest.test'
import HttpLogsViewModelTest from './viewmodel/HttpLogsViewModelTest.test'

export default function testsuite() {
  // ── Native 测试套件 ──
  ServerNativeTest()
  DiscoveryNativeTest()
  SendNativeTest()
  SecurityNativeTest()
  UtilityNativeTest()
  VersionNativeTest()
  LoopbackNativeTest()
  LoopbackTransferTest()

  // ── 解析测试套件 ──
  NativeEventParseTest()

  // ── Repository 业务逻辑测试套件 ──
  ServerRepositoryTest()
  DiscoveryRepositoryTest()
  SendRepositoryTest()
  WebShareRepositoryTest()
  ProgressLogicTest()
  ReceiveBehaviorTest()
  ReceiveTargetsTest()
  ReceiveTargetPrepOrderTest()
  FolderScanTest()
  SendFolderStagingTest()
  ReceiveSessionNameTest()
  ReceiveInterruptedCleanupTest()
  ProtocolToggleSettingsTest()
  SendOriginalSettingsTest()

  // ── model/ 迁移测试套件 ──
  BreakpointsTest()
  TypographyTest()
  PopupLayoutTest()
  SendPageLayoutTest()
  DeviceIdentityTest()
  SendDeviceGroupingTest()
  SendTextPreparationTest()
  MtaProtocolModelsTest()
  MtaDiscoveryGuardTest()
  MtaAutoAcceptTest()
  SessionArchiveRulesTest()
  ReceivedPathTest()
  SendFolderPathTest()
  FolderSummaryTest()
  SendProgressTest()
  DragDropParserTest()
  WebAddressTest()
  WebShareLayoutTest()
  PortalSiteTest()
  WebSettingsTest()
  ServerRunConfigTest()
  ShareInboxTest()
  LivePhotoTargetTest()

  // ── utils/ 迁移测试套件 ──
  MimeUtilsTest()
  FileTypeIconUtilTest()
  FormatUtilTest()
  IPValidatorTest()
  EventBusTest()
  ThemeModeUtilTest()
  NetworkPresentationTest()
  NetworkInterfaceRulesTest()
  NetworkInterfaceSelectionTest()
  SpeedEstimatorTest()
  MtaProgressUtilTest()
  LargeTransferUtilTest()
  StorageCheckTest()
  ProgressLogThrottleTest()
  PreferencesUtilTest()
  FingerprintIconsTest()
  FilePreviewPolicyTest()
  FileLocationUtilTest()
  FolderSelectionTest()
  GallerySelectOptionsTest()
  TransferLimitsTest()
  GallerySavePolicyTest()
  TextAlignUtilTest()
  WebAccessCodeTest()
  LogFileFormatTest()
  DebugLogBudgetTest()
  LogRedactionTest()

  // ── views/ 测试套件 ──
  SessionStatusBadgeTest()
  SessionErrorReasonTest()
  NoticeBannerTest()

  // ── service/ 迁移测试套件 ──
  SendLogicTest()
  ReceiveLogicTest()
  FavoritesServiceTest()
  ReceiveHistoryServiceTest()
  MtaSendProtocolTest()
  MtaProtocolTest()
  MtaMainFlowTest()
  MtaToggleGateTest()
  PermissionGuideTest()
  ActiveSessionFilterTest()
  MtaSendLogFilterTest()
  LogLevelsTest()
  LogFormatTest()
  LogChannelTest()
  MtaCryptoTest()
  TransferSessionRegistryTest()
  ChecksumPrepProgressTest()
  ChecksumBatchTest()
  HistorySegmentsTest()
  SessionHistoryStoreTest()
  SessionDraftStoreTest()
  SessionRecoveryServiceTest()
  TempWorkspaceSweepTest()
  CacheCleanupServiceTest()
  RegistriesTest()
  AdaptersTest()
  GallerySaveNameTest()
  GallerySaveLivePhotoTest()
  SendSessionRegistrationTest()
  SendDiagnosticsTest()
  PendingNavigationTest()
  TransferCenterTest()
  AccessibilitySummaryTest()
  SessionDetailTest()
  MainTabPromptTest()
  ReceiveHistoryItemTest()
  ReceiveHistorySelectionTest()
  PendingConfirmTest()
  SendPageTest()
  SendFailureCardViewModelTest()
  DeviceItemViewModelTest()
  ShareLinkViewModelTest()
  BackgroundAggregateTest()
  AdapterExtensibilityTest()
  NetworkSettingsViewModelTest()
  HttpLogsViewModelTest()
}
