// 两类历史保留容量的单一事实源（SSOT，Single Source of Truth）：修改任一上限只需改动本文件，
// 各自的裁剪实现与测试均引用此处常量（不使用散落在实现处的字面量）。
//
// 两个上限的计数单位不同且不可互换：任务历史按「会话」计数，文件接收历史按「文件」计数。
// 一次传输产生 1 条任务历史，却产生 N 条文件接收历史（N 为该次传输的文件数），
// 故两个上限数值相同并不代表保留的时间跨度相同——任务历史覆盖「上限」次传输，
// 接收历史只覆盖「上限 ÷ N」次传输。两个上限独立生效，不做相互换算。

/**
 * 任务历史裁剪目标（软上限），单位：会话。
 * 须为 SESSION_HISTORY_SEGMENT_SIZE 的整数倍。
 * 未超过硬上限时保留全部条目，使追加只写末段；超过硬上限时一次性裁回本值，
 * 将全量重写摊薄到多次追加一次。
 */
export const SESSION_HISTORY_CAPACITY: number = 750;

/**
 * 任务历史硬上限，单位：会话。
 * 超过本值后才触发裁剪，避免每追加一条就整体左移并重写全部段。
 */
export const SESSION_HISTORY_MAX_ENTRIES: number = 1000;

/**
 * 文件接收历史保留条数上限（有界 FIFO，最旧优先裁剪），单位：文件。
 * 须为 RECEIVE_HISTORY_SEGMENT_SIZE 的整数倍。
 */
export const RECEIVE_HISTORY_CAPACITY: number = 5000;

// ── 分段存储 ──
//
// 偏好存储只提供「按键整体覆写」，单键方案的每次写入都要序列化全量历史，
// 代价随保留条数线性增长——上限抬高后会直接变成主线程开销。
// 分段把集合切成若干段分别存放，未超过硬上限时新增条目只写当前活跃段，代价与总量解耦。
// 两类历史使用独立段大小；目标容量与硬上限都须为段大小的整数倍，
// 否则裁剪后末段会不足一段；批量裁剪发生在超过硬上限时，追加本身只写末段。
// 段数 = 目标容量 ÷ 段大小；硬上限允许额外一段，用于在裁剪前承接新增条目。
// 键布局契约见 HistorySegments.ets。

/** 任务历史分段的段大小（单段最多容纳的条目数）。 */
export const SESSION_HISTORY_SEGMENT_SIZE: number = 250;

/** 任务历史目标容量对应的段数；目标容量 = 段大小 × 段数。 */
export const SESSION_HISTORY_SEGMENT_COUNT: number = 3;

/** 任务历史硬上限对应的段数；多出的一段用于在裁剪前承接新增条目。 */
export const SESSION_HISTORY_MAX_SEGMENT_COUNT: number = 4;

/** 旧布局的段数：两类历史升级前相同，仅用于读取与清理兼容。 */
const HISTORY_LEGACY_SEGMENT_COUNT: number = 8;

/**
 * 任务历史读取/清理时探测的段数上限：取硬上限段数与旧布局段数的较大值。
 * 必须覆盖升级前已存在的旧段，否则降低容量后只探测新段数会把最新的旧段读丢；
 * 升容量时也无需手工同步该常量。
 */
export const SESSION_HISTORY_STORAGE_SEGMENT_COUNT: number =
  SESSION_HISTORY_MAX_SEGMENT_COUNT > HISTORY_LEGACY_SEGMENT_COUNT ?
    SESSION_HISTORY_MAX_SEGMENT_COUNT : HISTORY_LEGACY_SEGMENT_COUNT;

/** 文件接收历史分段的段大小。 */
export const RECEIVE_HISTORY_SEGMENT_SIZE: number = 250;

/** 文件接收历史分段段数；容量 = 段大小 × 段数。 */
export const RECEIVE_HISTORY_SEGMENT_COUNT: number = 20;

/**
 * 文件接收历史读取/清理时探测的段数上限：取当前段数与旧布局段数的较大值。
 * 升容量是加法（旧段仍有效）；降容量时也能读到超出当前段数的旧段，不因当前段数变小而丢数据。
 */
export const RECEIVE_HISTORY_STORAGE_SEGMENT_COUNT: number =
  RECEIVE_HISTORY_SEGMENT_COUNT > HISTORY_LEGACY_SEGMENT_COUNT ?
    RECEIVE_HISTORY_SEGMENT_COUNT : HISTORY_LEGACY_SEGMENT_COUNT;
