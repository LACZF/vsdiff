import { BinarySettings, FontSettings } from '../common/Settings';
import { AppTheme } from '../common/Theme';
import { FileDiff } from '../model/DiffModels';
import { DiffTab, TabKind } from '../model/DiffTab';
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

/**
 * 一个目录比较标签的宿主。重放与刷新参数保存在标签对象上，标签是 @Observed，
 * 参数变化后这里重新渲染并把新值同步进面板。
 */
@Component
struct DirTabHost {
  @ObjectLink tab: DiffTab;
  onCompared: (diff: FileDiff) => void = () => {};

  build() {
    DirectoryComparePanel({
      replayLeftUri: this.tab.replayLeftUri,
      replayRightUri: this.tab.replayRightUri,
      replayLeftName: this.tab.replayLeftName,
      replayRightName: this.tab.replayRightName,
      replayToken: this.tab.replayToken,
      refreshToken: this.tab.refreshToken,
      onCompared: (diff: FileDiff) => {
        this.onCompared(diff);
      }
    })
      .width('100%')
      .height('100%')
  }
}

/** 标签栏上的一个工作标签，订阅自己的 dirty 状态，高亮由父组件的 active 决定。 */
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

@Entry
@Component
struct Index {
  // 顶部标签栏只显示工作标签（文件比较 / 目录比较 / 文件差异对比，
  // 全部可同时打开多个），不设固定功能标签；应用首页即历史记录，
  // 通过各视图的返回入口回到历史或打开它的标签。
  @State activeKey: string = BASE_HISTORY;
  @State tabs: Array<DiffTab> = [];
  // 全屏查看对比文件：隐藏应用页头，保留标签栏（各标签仍可切换），
  // 系统状态栏与导航栏保持原样。
  @State fullscreen: boolean = false;
  private nextTabKey: number = 1;
  private fileTabCount: number = 0;
  private dirTabCount: number = 0;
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

  private findTab(key: string): DiffTab | undefined {
    for (let i = 0; i < this.tabs.length; i++) {
      if (this.tabs[i].key === key) {
        return this.tabs[i];
      }
    }
    return undefined;
  }

  private setFullscreen(on: boolean): void {
    if (this.fullscreen === on) {
      return;
    }
    this.fullscreen = on;
  }

  /** 选中历史功能标签，退出全屏并释放焦点。 */
  private selectBase(): void {
    this.setFullscreen(false);
    this.activeKey = BASE_HISTORY;
    this.getUIContext().getFocusController().clearFocus();
  }

  /**
   * 选中一个工作标签。对比标签进入全屏；文件 / 目录比较标签是功能面板，
   * 展示时保持页头可见并释放焦点。
   */
  private selectWorkTab(tab: DiffTab): void {
    this.activeKey = tab.key;
    if (tab.kind === TabKind.Diff) {
      this.setFullscreen(true);
    } else {
      this.setFullscreen(false);
      this.getUIContext().getFocusController().clearFocus();
    }
  }

  /** 按 key 选中工作标签；标签已不存在或就是历史时回历史功能标签。 */
  private selectTabOrBase(key: string): void {
    if (this.isBaseKey(key)) {
      this.selectBase();
      return;
    }
    const tab: DiffTab | undefined = this.findTab(key);
    if (tab === undefined) {
      this.selectBase();
      return;
    }
    this.selectWorkTab(tab);
  }

  private newWorkTab(kind: TabKind, title: string, origin: string): DiffTab {
    const tab: DiffTab = new DiffTab();
    tab.key = `tab-${this.nextTabKey}`;
    this.nextTabKey += 1;
    tab.kind = kind;
    tab.title = title;
    tab.origin = origin;
    return tab;
  }

  /**
   * “新建空文件对比”：不创建临时文件，直接用两个空白编辑区打开一个对比标签，
   * 编辑后点击保存才选择实际路径。
   */
  private openEmptyCompare(): void {
    this.pushDiff(FileService.blankDiff());
  }

  /** 新建一个文件比较标签，可与已有标签同时打开。 */
  private openFileCompareTab(): void {
    this.fileTabCount += 1;
    const title: string = this.fileTabCount === 1 ? '文件比较' : `文件比较 ${this.fileTabCount}`;
    const tab: DiffTab = this.newWorkTab(TabKind.File, title, BASE_HISTORY);
    this.tabs = this.tabs.concat([tab]);
    this.selectWorkTab(tab);
  }

  /**
   * 新建一个目录比较标签，可与已有标签同时打开；传入历史记录时按记录重放，
   * 同一对目录已打开过则直接切回原标签。
   */
  private openDirectoryTab(record: HistoryRecord | undefined): void {
    if (record !== undefined) {
      for (let i = 0; i < this.tabs.length; i++) {
        const tab: DiffTab = this.tabs[i];
        if (tab.kind === TabKind.Directory && tab.replayLeftUri === record.leftRef &&
          tab.replayRightUri === record.rightRef) {
          this.selectWorkTab(tab);
          return;
        }
      }
    }
    this.dirTabCount += 1;
    const fallback: string = this.dirTabCount === 1 ? '目录比较' : `目录比较 ${this.dirTabCount}`;
    const title: string = record !== undefined ?
      this.pairTitle(record.leftLabel, record.rightLabel, fallback) : fallback;
    const tab: DiffTab = this.newWorkTab(TabKind.Directory, title, BASE_HISTORY);
    if (record !== undefined) {
      tab.replayLeftUri = record.leftRef;
      tab.replayRightUri = record.rightRef;
      tab.replayLeftName = record.leftLabel;
      tab.replayRightName = record.rightLabel;
      tab.replayToken = 1;
    }
    this.tabs = this.tabs.concat([tab]);
    this.selectWorkTab(tab);
  }

  /**
   * 打开一个对比标签。每次打开都新建标签，互不覆盖，切换标签时各自的
   * 编辑内容和未保存状态都会保留。
   */
  private pushDiff(diff: FileDiff): void {
    // 记录当前所处的标签，差异视图返回时切回它。
    let origin: string = BASE_HISTORY;
    if (this.isBaseKey(this.activeKey)) {
      origin = this.activeKey;
    } else {
      const active: DiffTab | undefined = this.findTab(this.activeKey);
      if (active !== undefined && active.kind !== TabKind.Diff) {
        origin = active.key;
      }
    }
    // 同一对文件已经打开过就直接切回原标签（保留其中的编辑状态），不再重复新增。
    const identity: string = this.diffIdentity(diff);
    if (identity.length > 0) {
      for (let i = 0; i < this.tabs.length; i++) {
        if (this.tabs[i].kind === TabKind.Diff && this.diffIdentity(this.tabs[i].diff) === identity) {
          this.activeKey = this.tabs[i].key;
          this.setFullscreen(true);
          return;
        }
      }
    }
    const tab: DiffTab = this.newWorkTab(TabKind.Diff, this.diffTitle(diff), origin);
    tab.diff = diff;
    this.tabs = this.tabs.concat([tab]);
    this.activeKey = tab.key;
    // 打开对比默认进入全屏：页面只留标签栏和差异视图。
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

  /** 用左右标签生成标题：同名只显示一个，都为空用兜底文案。 */
  private pairTitle(leftLabel: string, rightLabel: string, fallback: string): string {
    if (leftLabel.length === 0 && rightLabel.length === 0) {
      return fallback;
    }
    if (leftLabel === rightLabel || rightLabel.length === 0) {
      return leftLabel;
    }
    if (leftLabel.length === 0) {
      return rightLabel;
    }
    return `${leftLabel} ↔ ${rightLabel}`;
  }

  private diffTitle(diff: FileDiff): string {
    return this.pairTitle(diff.leftLabel, diff.rightLabel, '未命名');
  }

  /**
   * 差异视图的返回：回到打开它的那个标签（历史或文件 / 目录比较标签），
   * 不关闭对比标签，未保存的编辑内容继续保留，可随时从顶部标签栏切回来。
   */
  private goBackFromTab(tab: DiffTab): void {
    if (AppStorage.get<boolean>('diffEditSaving') ?? false) {
      return;
    }
    this.selectTabOrBase(tab.origin);
  }

  /** 任一对比标签保存写回后，刷新所有已打开的目录比较标签。 */
  private refreshDirectoryTabs(): void {
    for (let i = 0; i < this.tabs.length; i++) {
      if (this.tabs[i].kind === TabKind.Directory) {
        this.tabs[i].refreshToken += 1;
      }
    }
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
      this.selectTabOrBase(tab.origin);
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
    if (this.isBaseKey(this.activeKey)) {
      return false;
    }
    const tab: DiffTab | undefined = this.findTab(this.activeKey);
    // 文件 / 目录比较标签：系统返回切回历史功能标签。
    if (tab !== undefined && tab.kind !== TabKind.Diff) {
      this.selectBase();
      return true;
    }
    if (AppStorage.get<boolean>('diffEditSaving') ?? false) {
      // 保存进行中，先等待写入完成，避免返回与异步保存互相抢跑。
      return true;
    }
    let origin: string = BASE_HISTORY;
    if (tab !== undefined) {
      origin = tab.origin;
    }
    this.selectTabOrBase(origin);
    return true;
  }

  build() {
    Column() {
      // 顶部一条应用栏：非全屏时带 logo 与标题，工作标签与“＋ 新建”
      // 始终在同一行垂直对齐显示；全屏时只保留标签与“＋ 新建”。
      this.topBar()
      Stack({ alignContent: Alignment.TopStart }) {
        HistoryPanel({
          active: this.activeKey === BASE_HISTORY,
          onCompared: (diff: FileDiff) => {
            this.pushDiff(diff);
          },
          onOpenDirectory: (record: HistoryRecord) => {
            this.openDirectoryTab(record);
          }
        })
          .width('100%')
          .height('100%')
          .visibility(this.activeKey === BASE_HISTORY ? Visibility.Visible : Visibility.None)
        ForEach(this.tabs, (tab: DiffTab) => {
          if (tab.kind === TabKind.Diff) {
            DiffTabHost({
              tab: tab,
              fullscreen: this.fullscreen,
              onBack: () => {
                this.goBackFromTab(tab);
              },
              onSynced: () => {
                this.refreshDirectoryTabs();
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
          } else if (tab.kind === TabKind.File) {
            FileComparePanel({
              onCompared: (diff: FileDiff) => {
                this.pushDiff(diff);
              }
            })
              .width('100%')
              .height('100%')
              .visibility(this.activeKey === tab.key ? Visibility.Visible : Visibility.None)
          } else {
            DirTabHost({
              tab: tab,
              onCompared: (diff: FileDiff) => {
                this.pushDiff(diff);
              }
            })
              .width('100%')
              .height('100%')
              .visibility(this.activeKey === tab.key ? Visibility.Visible : Visibility.None)
          }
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
  topBar() {
    Row({ space: 10 }) {
      if (!this.fullscreen) {
        Text('TD')
          .fontSize(13)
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
          Text('TwinDiff')
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor(AppTheme.text)
          Text('文件、目录与空白文件差异比较')
            .fontSize(10)
            .fontColor(AppTheme.textDim)
        }
        .alignItems(HorizontalAlign.Start)
      }
      // 工作标签横向滚动区，与“＋ 新建”处于同一行、垂直居中对齐。
      Scroll() {
        Row({ space: 6 }) {
          ForEach(this.tabs, (tab: DiffTab) => {
            TabChip({
              tab: tab,
              active: this.activeKey === tab.key,
              onSelect: () => {
                this.selectWorkTab(tab);
              },
              onClose: () => {
                this.requestCloseTab(tab);
              }
            })
          }, (tab: DiffTab) => tab.key)
        }
      }
      .layoutWeight(1)
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      Text('＋ 新建')
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor('#FFFFFF')
        .padding({ left: 12, right: 12, top: 7, bottom: 7 })
        .backgroundColor(AppTheme.accent)
        .borderRadius(8)
        .bindMenu([
          {
            value: '新建文件比较',
            action: () => {
              this.openFileCompareTab();
            }
          },
          {
            value: '新建目录比较',
            action: () => {
              this.openDirectoryTab(undefined);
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
    .padding({ left: 16, right: 16, top: 10, bottom: 10 })
    .backgroundColor(AppTheme.bgElevated)
    .border({ width: { bottom: 1 }, color: AppTheme.border })
  }
}
