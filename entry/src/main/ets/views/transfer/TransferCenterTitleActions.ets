/**
 * TransferCenterTitleActions.ets — 标题栏入口装配
 *
 * 任务标题栏菜单与「本机信息」半模态参数集中于此，主入口页签与路由页面外壳共用同一份装配，
 * 避免两个外壳各自内联造成行为与参数漂移。
 */

import { getSheetLayout, SheetLayout } from '../../common/PopupLayout';
import { getStringSync } from '../../utils/ResourceUtil';
import {
  HdsNavigationIconOptions,
  HdsNavigationMenuContentOptions,
  HdsNavigationMenuItemOptions,
  TextStyleMode
} from '@kit.UIDesignKit';

/** 标题栏菜单动作注入（由应用外壳提供，模块本身不持有任何状态）。 */
export interface TransferCenterTitleActions {
  onOpenFileHistory: () => void
  onClearSessionHistory: () => void
  onEnterSelection: () => void
}

// 菜单栏最多直接显示的项数：自动生成的「更多」入口自身也占用一个槽位，
// 故取值为「期望直接显示项数 + 1」。本场景直接显示文字型「多选」，
// 「文件接收历史」与「清空任务历史」收进原生溢出菜单。
const DIRECT_MENU_ITEM_COUNT: number = 2;

/**
 * 构造任务标题栏菜单内容：文字型「多选」常驻标题栏，其余入口收进自动溢出的「更多」菜单；
 * 「多选」与「清空任务历史」在无可清除内容（历史条数 + 已终态可见会话数为零）时置灰不可用。
 * 文字型菜单项的 label 需传字符串：组件不解析 Resource。
 * 图标以资源引用传入、档位留空（组件默认档位），尺寸与返回箭头相当；
 * 返回箭头不在本模块内，保持系统默认尺寸。
 * @param uiContext 用于解析本地化文案
 * @param clearableCount 可清除计数（历史条数 + 已终态可见会话数），为零即置灰。
 */
export function buildTransferCenterMenuContent(uiContext: UIContext, clearableCount: number,
  actions: TransferCenterTitleActions): HdsNavigationMenuContentOptions {
  let fileHistory: HdsNavigationMenuItemOptions = {
    content: {
      icon: $r('sys.symbol.arrow_counterclockwise_clock'),
      label: $r('app.string.transfer_center_file_history_entry'),
      action: () => {
        actions.onOpenFileHistory();
      }
    }
  };
  let clearHistoryContent: HdsNavigationIconOptions = {
    icon: $r('sys.symbol.trash'),
    label: $r('app.string.transfer_center_clear_history'),
    isEnabled: clearableCount > 0,
    action: () => {
      actions.onClearSessionHistory();
    }
  };
  let clearHistory: HdsNavigationMenuItemOptions = { content: clearHistoryContent };
  let enterSelectionContent: HdsNavigationIconOptions = {
    label: getStringSync(uiContext, $r('app.string.a11y_multi_select_enter')),
    type: TextStyleMode.NORMAL,
    isEnabled: clearableCount > 0,
    action: () => {
      actions.onEnterSelection();
    }
  };
  let enterSelection: HdsNavigationMenuItemOptions = { content: enterSelectionContent };
  let items: Array<HdsNavigationMenuItemOptions> = [enterSelection, fileHistory, clearHistory];
  return { value: items, maxCount: DIRECT_MENU_ITEM_COUNT };
}

/** 多选模式标题栏动作注入。 */
export interface TransferCenterSelectionActions {
  onSelectAll: () => void
  onDeleteSelected: () => void
}

/**
 * 构造任务多选模式的标题栏菜单：文字型首项与「删除」。
 * 首项文案随勾选状态在「全选」「取消全选」间切换（可勾选行全部勾选后为后者）。
 * 删除不带数量（数量由标题栏标题展示）；文字颜色由标题栏 menuStyle.textColor 统一提供。
 * 取消由标题栏返回按钮与系统返回承担。「删除」在未勾选任何条目时置灰。
 * 文字型菜单项的 label 需传字符串：组件不解析 Resource。
 * @param uiContext 用于解析本地化文案
 * @param selectedCount 当前勾选条数
 * @param allSelected 可勾选行是否已全部勾选，是则首项文案为「取消全选」
 */
export function buildTransferCenterSelectionMenu(uiContext: UIContext, selectedCount: number,
  allSelected: boolean, actions: TransferCenterSelectionActions): HdsNavigationMenuContentOptions {
  let selectAllLabel: string = getStringSync(uiContext, allSelected ?
    $r('app.string.multi_select_deselect_all') : $r('app.string.multi_select_all'));
  let deleteLabel: string = getStringSync(uiContext, $r('app.string.multi_select_delete'));
  let selectAll: HdsNavigationMenuItemOptions = {
    content: {
      label: selectAllLabel,
      type: TextStyleMode.NORMAL,
      action: () => {
        actions.onSelectAll();
      }
    }
  };
  let deleteSelected: HdsNavigationMenuItemOptions = {
    content: {
      label: deleteLabel,
      type: TextStyleMode.NORMAL,
      isEnabled: selectedCount > 0,
      action: () => {
        actions.onDeleteSelected();
      }
    }
  };
  let items: Array<HdsNavigationMenuItemOptions> = [selectAll, deleteSelected];
  let maxCount: number = items.length;
  return { value: items, maxCount: maxCount };
}

/**
 * 「本机信息」半模态参数：底部弹窗两档可拖拽（设置 detents 后 height 失效，
 * 元组首个元素为初始高度，档位顺序不要求递增），首档取近满高以铺开四段信息；
 * 居中弹窗无档位语义，高度取 90%。
 * 网络接口在协议卡片内原位展开，本弹窗不挂返回键拦截，系统返回直接关闭。
 */
export function buildLocalDeviceSheetOptions(widthBp: WidthBreakpoint, windowWidthVp: number,
  sidebarActive: boolean = false): SheetOptions {
  let layout: SheetLayout = getSheetLayout(widthBp, windowWidthVp, sidebarActive);
  let options: SheetOptions;
  if (layout.preferCenter) {
    options = {
      width: layout.width,
      preferType: SheetType.CENTER,
      height: '90%',
      blurStyle: BlurStyle.Regular,
      title: {
        title: $r('app.string.settings_group_local_device'),
        subtitle: ''
      },
      showClose: true
    };
  } else {
    // 设置 detents 后 height 被忽略，首元素为初始高度，可拖拽切换档位
    options = {
      width: layout.width,
      preferType: SheetType.BOTTOM,
      detents: ['90%', '50%'],
      blurStyle: BlurStyle.Regular,
      title: {
        title: $r('app.string.settings_group_local_device'),
        subtitle: ''
      },
      showClose: true
    };
  }
  return options;
}
