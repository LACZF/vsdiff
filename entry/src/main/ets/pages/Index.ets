import { BinarySettings, FontSettings } from '../common/Settings';
import { AppTheme } from '../common/Theme';
import { FileDiff } from '../model/DiffModels';
import { DiffTab } from '../model/DiffTab';
import { HistoryRecord } from '../model/HistoryModels';
import { FileService } from '../core/FileService';
import { HistoryService } from '../core/HistoryService';
import { DirectoryComparePanel } from '../view/DirectoryComparePanel';
import { FileComparePanel } from '../view/FileComparePanel';
import { DiffView } from '../view/DiffView';
import { HistoryPanel } from '../view/HistoryPanel';

/**
 * 一个对比标签的差异视图宿主。是否可见由父组件按 activeKey 计算后决定，
 * 切换标签时无需重建 DiffView，未保存的编辑内容会保留。
 */
@Component
struct DiffTabHost {
  @ObjectLink tab: DiffTab;
  @Prop fullscreen: boolean = false;
  onBack: () => void = () => {};
  onSynced: () => void = () => {};
  onToggleFullscreen: () => void = () => {};

  build() {
    DiffView({
      session: this.tab.diff,
      fullscreen: this.fullscreen,
      onBack: () => {
        this.onBack();
      },
      onSynced: () => {
        this.onSynced();
      },
      onEditDirtyChange: (dirty: boolean) => {
        this.tab.dirty = dirty;
      },
      onToggleFullscreen: () => {
        this.onToggleFullscreen();
      }
    })
      .width('100%')
      .height('100%')
  }
}

/** 标签栏上的一个对比标签，订阅自己的 dirty 状态，高亮由父组件的 active 决定。 */
@Component
struct TabChip {
  @ObjectLink tab: DiffTab;
  @Prop active: boolean = false;
  onSelect: () => void = () => {};
  onClose: () => void = () => {};

  build() {
    Row({ space: 6 }) {
      if (this.tab.dirty) {
        Text('●')
          .fontSize(8)
          .fontColor(AppTheme.modifiedText)
      }
      Text(this.tab.title)
        .fontSize(11)
        .fontColor(this.active ? AppTheme.text : AppTheme.textDim)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: 200 })
        .onClick(() => {
          this.onSelect();
        })
      Text('×')
        .fontSize(13)
        .fontColor(AppTheme.textDim)
        .width(22)
        .height(22)
        .textAlign(TextAlign.Center)
        .borderRadius(11)
        .backgroundColor(AppTheme.bgHover)
        .onClick(() => {
          this.onClose();
        })
    }
    .padding({ left: 10, right: 4, top: 4, bottom: 4 })
    .backgroundColor(this.active ? AppTheme.accentSoft : AppTheme.bgPanel)
    .border({
      width: 1,
      color: this.active ? AppTheme.accentDim : AppTheme.border
    })
    .borderRadius(8)
  }
}

const BASE_HISTORY: string = 'view-0';
const BASE_FILE: string = 'view-1';
const BASE_DIRECTORY: string = 'view-2';

@Entry
@Component
struct Index {
  // 顶部标签栏同时承载三个功能标签和所有打开过的对比标签。
  @State activeKey: string = BASE_HISTORY;
  // 每打开一次比较就追加一个对比标签，标签之间独立保留编辑状态。
  @State tabs: Array<DiffTab> = [];
  @State replayLeftUri: string = '';
  @State replayRightUri: string = '';
  @State replayLeftName: string = '';
  @State replayRightName: string = '';
  @State replayToken: number = 0;
  @State directoryRefreshToken: number = 0;
  // 全屏查看对比文件：隐藏应用页头，保留标签栏（文件与功能标签仍可切换），
  // 系统状态栏与导航栏保持原样。
  @State fullscreen: boolean = false;
  private nextTabKey: number = 1;
  private closeConfirming: boolean = false;

  aboutToAppear(): void {
    try {
      const context = this.getUIContext().getHostContext();
      if (context !== undefined) {
        HistoryService.init(context);
      }
    } catch (e) {
      // EntryAbility 已初始化时，这里失败不应影响页面加载。
    }
    FontSettings.ensurePersisted();
    BinarySettings.ensurePersisted();
  }

  private isBaseKey(key: string): boolean {
    return key.indexOf('view-') === 0;
  }

  private setFullscreen(on: boolean): void {
    if (this.fullscreen === on) {
      return;
    }
    this.fullscreen = on;
  }

  private selectBase(key: string): void {
    // 回到功能面板时一定退出全屏，恢复页头显示，否则用户无法使用“新建”入口。
    this.setFullscreen(false);
    this.activeKey = key;
    // 离开对比视图时主动释放焦点，避免隐藏起来的编辑器继续占着输入焦点和软键盘。
    this.getUIContext().getFocusController().clearFocus();
  }

  private openHistoryDirectory(record: HistoryRecord): void {
    this.replayLeftUri = record.leftRef;
    this.replayRightUri = record.rightRef;
    this.replayLeftName = record.leftLabel.length > 0 ? record.leftLabel : record.leftRef;
    this.replayRightName = record.rightLabel.length > 0 ? record.rightLabel : record.rightRef;
    this.replayToken += 1;
    this.selectBase(BASE_DIRECTORY);
  }

  /**
   * “新建空文件对比”：不创建临时文件，直接用两个空白编辑区打开一个对比标签，
   * 编辑后点击保存才选择实际路径。
   */
  private openEmptyCompare(): void {
    this.pushDiff(FileService.blankDiff());
  }

  /**
   * 打开一个对比标签。每次打开都新建标签，互不覆盖，切换标签时各自的
   * 编辑内容和未保存状态都会保留。
   */
  private pushDiff(diff: FileDiff): void {
    const origin: string = this.isBaseKey(this.activeKey) ? this.activeKey : BASE_HISTORY;
    // 同一对文件已经打开过就直接切回原标签（保留其中的编辑状态），不再重复新增。
    const identity: string = this.diffIdentity(diff);
    if (identity.length > 0) {
      for (let i = 0; i < this.tabs.length; i++) {
        if (this.diffIdentity(this.tabs[i].diff) === identity) {
          this.activeKey = this.tabs[i].key;
          this.setFullscreen(true);
          return;
        }
      }
    }
    const tab: DiffTab = new DiffTab();
    tab.key = `tab-${this.nextTabKey}`;
    this.nextTabKey += 1;
    tab.title = this.diffTitle(diff);
    tab.diff = diff;
    tab.origin = origin;
    this.tabs = this.tabs.concat([tab]);
    this.activeKey = tab.key;
    // 打开对比默认进入全屏：页面只留文件/功能标签和差异视图。
    this.setFullscreen(true);
  }

  /**
   * 对比标签的去重身份：同一对文件（左右文件引用都相同）只开一个标签。
   * 空白对比、两侧都还没有路径的会话没有身份，每次“新建”都开新标签。
   */
  private diffIdentity(diff: FileDiff): string {
    if (diff.scratchLeft || diff.scratchRight) {
      return '';
    }
    if (diff.leftRef.length === 0 && diff.rightRef.length === 0) {
      return '';
    }
    return `${diff.leftRef}\n${diff.rightRef}`;
  }

  private diffTitle(diff: FileDiff): string {
    if (diff.leftLabel.length === 0 && diff.rightLabel.length === 0) {
      return '未命名';
    }
    if (diff.leftLabel === diff.rightLabel || diff.rightLabel.length === 0) {
      return diff.leftLabel;
    }
    if (diff.leftLabel.length === 0) {
      return diff.rightLabel;
    }
    return `${diff.leftLabel} ↔ ${diff.rightLabel}`;
  }

  private selectTab(tab: DiffTab): void {
    this.activeKey = tab.key;
    // 点击对比标签同样默认进入全屏。
    this.setFullscreen(true);
  }

  /**
   * 差异视图的返回：回到打开它的功能标签，不关闭对比标签，
   * 未保存的编辑内容继续保留，可随时从顶部标签栏切回来。
   */
  private goBackFromTab(tab: DiffTab): void {
    if (AppStorage.get<boolean>('diffEditSaving') ?? false) {
      return;
    }
    this.selectBase(tab.origin);
  }

  private requestCloseTab(tab: DiffTab): void {
    if (tab.dirty) {
      this.confirmCloseTab(tab);
      return;
    }
    this.closeTab(tab);
  }

  private closeTab(tab: DiffTab): void {
    let index: number = -1;
    for (let i = 0; i < this.tabs.length; i++) {
      if (this.tabs[i].key === tab.key) {
        index = i;
        break;
      }
    }
    if (index < 0) {
      return;
    }
    const wasActive: boolean = this.activeKey === tab.key;
    const next: Array<DiffTab> = this.tabs.slice();
    next.splice(index, 1);
    this.tabs = next;
    if (wasActive) {
      this.selectBase(tab.origin);
    }
  }

  private async confirmCloseTab(tab: DiffTab): Promise<void> {
    if (this.closeConfirming) {
      return;
    }
    this.closeConfirming = true;
    AppStorage.setOrCreate('diffExitDialogOpen', true);
    try {
      const result = await this.getUIContext().getPromptAction().showDialog({
        title: '关闭对比',
        message: `“${tab.title}”还有未保存的修改，关闭标签会丢失这些修改。确定关闭？`,
        buttons: [
          { text: '继续编辑', color: AppTheme.accent },
          { text: '放弃并关闭', color: AppTheme.removedText }
        ]
      });
      if (result.index === 1) {
        this.closeTab(tab);
      }
    } catch (e) {
      // 对话框失败时保持标签，避免丢失未保存修改。
    } finally {
      this.closeConfirming = false;
      AppStorage.setOrCreate('diffExitDialogOpen', false);
    }
  }

  onBackPress(): boolean {
    // 全屏时系统返回只退出全屏，不离开当前对比。
    if (this.fullscreen) {
      this.setFullscreen(false);
      return true;
    }
    if (!this.isBaseKey(this.activeKey)) {
      if (AppStorage.get<boolean>('diffEditSaving') ?? false) {
        // 保存进行中，先等待写入完成，避免返回与异步保存互相抢跑。
        return true;
      }
      let origin: string = BASE_HISTORY;
      for (let i = 0; i < this.tabs.length; i++) {
        if (this.tabs[i].key === this.activeKey) {
          origin = this.tabs[i].origin;
          break;
        }
      }
      this.selectBase(origin);
      return true;
    }
    if (this.activeKey !== BASE_HISTORY) {
      this.selectBase(BASE_HISTORY);
      return true;
    }
    return false;
  }

  build() {
    Column() {
      // 全屏只隐藏应用页头：标签栏（文件与功能标签）保留，方便随时切换对比。
      if (!this.fullscreen) {
        this.header()
      }
      this.tabBar()
      Stack({ alignContent: Alignment.TopStart }) {
        HistoryPanel({
          active: this.activeKey === BASE_HISTORY,
          onCompared: (diff: FileDiff) => {
            this.pushDiff(diff);
          },
          onOpenDirectory: (record: HistoryRecord) => {
            this.openHistoryDirectory(record);
          }
        })
          .width('100%')
          .height('100%')
          .visibility(this.activeKey === BASE_HISTORY ? Visibility.Visible : Visibility.None)
        FileComparePanel({
          onCompared: (diff: FileDiff) => {
            this.pushDiff(diff);
          }
        })
          .width('100%')
          .height('100%')
          .visibility(this.activeKey === BASE_FILE ? Visibility.Visible : Visibility.None)
        DirectoryComparePanel({
          replayLeftUri: this.replayLeftUri,
          replayRightUri: this.replayRightUri,
          replayLeftName: this.replayLeftName,
          replayRightName: this.replayRightName,
          replayToken: this.replayToken,
          refreshToken: this.directoryRefreshToken,
          onCompared: (diff: FileDiff) => {
            this.pushDiff(diff);
          }
        })
          .width('100%')
          .height('100%')
          .visibility(this.activeKey === BASE_DIRECTORY ? Visibility.Visible : Visibility.None)
        ForEach(this.tabs, (tab: DiffTab) => {
          DiffTabHost({
            tab: tab,
            fullscreen: this.fullscreen,
            onBack: () => {
              this.goBackFromTab(tab);
            },
            onSynced: () => {
              this.directoryRefreshToken += 1;
            },
            onToggleFullscreen: () => {
              this.setFullscreen(!this.fullscreen);
            }
          })
            .width('100%')
            .height('100%')
            // 非激活标签必须在宿主这一层就隐藏：只隐藏内部的 DiffView 会留下一个
            // 全屏空节点压在面板上面，吞掉面板里的点击和滚动。
            .visibility(this.activeKey === tab.key ? Visibility.Visible : Visibility.None)
        }, (tab: DiffTab) => tab.key)
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppTheme.bg)
  }

  @Builder
  tabBar() {
    Scroll() {
      Row({ space: 6 }) {
        this.baseChip('历史', BASE_HISTORY)
        this.baseChip('文件比较', BASE_FILE)
        this.baseChip('目录比较', BASE_DIRECTORY)
        ForEach(this.tabs, (tab: DiffTab) => {
          TabChip({
            tab: tab,
            active: this.activeKey === tab.key,
            onSelect: () => {
              this.selectTab(tab);
            },
            onClose: () => {
              this.requestCloseTab(tab);
            }
          })
        }, (tab: DiffTab) => tab.key)
      }
      .padding({ left: 12, right: 12 })
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
    .height(44)
    .backgroundColor(AppTheme.bgElevated)
    .border({ width: { bottom: 1 }, color: AppTheme.border })
  }

  @Builder
  baseChip(title: string, key: string) {
    Text(title)
      .fontSize(11)
      .fontColor(this.activeKey === key ? AppTheme.text : AppTheme.textDim)
      .padding({ left: 10, right: 10, top: 4, bottom: 4 })
      .backgroundColor(this.activeKey === key ? AppTheme.accentSoft : AppTheme.bgPanel)
      .border({
        width: 1,
        color: this.activeKey === key ? AppTheme.accentDim : AppTheme.border
      })
      .borderRadius(8)
      .onClick(() => {
        this.selectBase(key);
      })
  }

  @Builder
  header() {
    Row({ space: 10 }) {
      Text('VS')
        .fontSize(15)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')
        .width(38)
        .height(38)
        .textAlign(TextAlign.Center)
        .borderRadius(10)
        .linearGradient({
          angle: 135,
          colors: [['#0E639C', 0.0], ['#007ACC', 1.0]]
        })
      Column({ space: 2 }) {
        Text('VsDiff')
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppTheme.text)
        Text('文件、目录与空白文件差异比较')
          .fontSize(10)
          .fontColor(AppTheme.textDim)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Text('＋ 新建')
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor('#FFFFFF')
        .padding({ left: 12, right: 12, top: 7, bottom: 7 })
        .backgroundColor(AppTheme.accent)
        .borderRadius(8)
        .bindMenu([
          {
            value: '文件比较',
            action: () => {
              this.selectBase(BASE_FILE);
            }
          },
          {
            value: '目录比较',
            action: () => {
              this.selectBase(BASE_DIRECTORY);
            }
          },
          {
            value: '新建空文件对比',
            action: () => {
              this.openEmptyCompare();
            }
          }
        ])
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 10 })
  }
}
