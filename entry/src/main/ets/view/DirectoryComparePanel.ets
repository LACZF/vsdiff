import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppTheme } from '../common/Theme';
import { Format } from '../common/Format';
import { FileDiff } from '../model/DiffModels';
import { DirCompareResult, DirEntry, EntryStatus } from '../model/DirModels';
import { DirTreeBuilder, DirTreeRow } from '../model/DirTree';
import { DirectoryCompareEngine } from '../core/DirectoryCompare';
import { FileService, PickerService, SelectedItem, delay } from '../core/FileService';
import { HistoryService } from '../core/HistoryService';
import { PersistPermission } from '../core/PersistPermission';

/**
 * 目录比较入口与结果列表。
 */
@Component
export struct DirectoryComparePanel {
  @State leftUri: string = '';
  @State leftName: string = '';
  @State rightUri: string = '';
  @State rightName: string = '';
  @State busy: boolean = false;
  @State scanning: boolean = false;
  @State errorText: string = '';

  @State result: DirCompareResult = new DirCompareResult();
  @State hasResult: boolean = false;
  @State filter: number = 0;
  @State searchText: string = '';
  @State filtered: Array<DirEntry> = [];
  @State treeRows: Array<DirTreeRow> = [];
  @State collapsedPaths: Array<string> = [];
  @State totalFiltered: number = 0;
  @State openingPath: string = '';
  @State copyingPath: string = '';
  @State operationNotice: string = '';
  @State operationError: boolean = false;

  @Prop replayLeftUri: string = '';
  @Prop replayRightUri: string = '';
  @Prop replayLeftName: string = '';
  @Prop replayRightName: string = '';
  @Prop @Watch('onReplayTokenChanged') replayToken: number = 0;
  @Prop @Watch('onRefreshTokenChanged') refreshToken: number = 0;

  onCompared: (diff: FileDiff) => void = () => {};

  aboutToAppear(): void {
    // 标签创建时可能已带着重放参数（从历史记录打开的目录比较）。
    // @Watch 在 @Prop 初始赋值时不会触发，这里主动应用一次，
    // 让面板直接开始扫描并进入结果页，而不是停在目录选择页。
    if (this.replayToken > 0) {
      this.applyReplay();
    }
  }

  private listLimit: number = 3000;
  private pendingReplay: boolean = false;
  private pendingExternalRefresh: boolean = false;

  private onReplayTokenChanged(): void {
    this.applyReplay();
  }

  private onRefreshTokenChanged(): void {
    if (this.refreshToken <= 0 || !this.hasResult) {
      return;
    }
    if (this.scanning || this.copyingPath.length > 0) {
      this.pendingExternalRefresh = true;
      return;
    }
    this.refreshResult();
  }

  private applyReplay(): void {
    if (this.replayToken <= 0 || this.replayLeftUri.length === 0 ||
      this.replayRightUri.length === 0) {
      return;
    }
    this.leftUri = this.replayLeftUri;
    this.leftName = this.replayLeftName.length > 0 ? this.replayLeftName : this.replayLeftUri;
    this.rightUri = this.replayRightUri;
    this.rightName = this.replayRightName.length > 0 ? this.replayRightName : this.replayRightUri;
    this.errorText = '';
    this.operationNotice = '';
    this.hasResult = false;
    if (this.scanning) {
      // 上一次扫描结束后再按新的历史路径重新开始，避免结果与路径错位。
      this.pendingReplay = true;
      return;
    }
    this.compare();
  }

  private async chooseLeft(): Promise<void> {
    await this.choose(true);
  }

  private async chooseRight(): Promise<void> {
    await this.choose(false);
  }

  private async choose(left: boolean): Promise<void> {
    if (this.busy || this.copyBusy()) {
      return;
    }
    this.busy = true;
    this.errorText = '';
    this.operationNotice = '';
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const item: SelectedItem | undefined = await PickerService.pickFolder(context);
      if (item !== undefined) {
        if (left) {
          this.leftUri = item.uri;
          this.leftName = item.name;
        } else {
          this.rightUri = item.uri;
          this.rightName = item.name;
        }
      }
    } catch (e) {
      const error = e as BusinessError;
      if (!this.isCanceled(error)) {
        this.errorText = `选择文件夹失败：${error.message}`;
      }
    } finally {
      this.busy = false;
    }
  }

  private isCanceled(error: BusinessError): boolean {
    return error.code === 13900042 || error.code === 16000003;
  }

  private async compare(): Promise<void> {
    if (this.leftUri.length === 0 || this.rightUri.length === 0 || this.scanning) {
      return;
    }
    this.scanning = true;
    this.errorText = '';
    this.operationNotice = '';
    try {
      // 重启后从历史记录打开目录时，先激活持久化授权，否则扫描会报权限不足。
      // 这一步也放进 try，任何异常都要复位 scanning，否则后续打开文件会被 busy 判定挡住。
      await PersistPermission.activate([this.leftUri, this.rightUri]);
      await delay(30);
      const result: DirCompareResult = await DirectoryCompareEngine.compare(
        this.leftUri, this.rightUri, this.leftName, this.rightName);
      if (result.error.length > 0) {
        this.errorText = result.error;
        this.hasResult = false;
      } else {
        this.result = result;
        this.hasResult = true;
        this.filter = 0;
        this.searchText = '';
        this.collapsedPaths = [];
        HistoryService.addDirectory(result, this.leftUri, this.rightUri,
          this.leftName, this.rightName);
        this.applyFilter();
      }
    } catch (e) {
      const error = e as BusinessError;
      this.errorText = `目录比较失败：${error.message}`;
      this.hasResult = false;
    } finally {
      this.scanning = false;
      if (this.pendingReplay) {
        this.pendingReplay = false;
        this.applyReplay();
      }
      if (this.pendingExternalRefresh) {
        this.pendingExternalRefresh = false;
        this.refreshResult();
      }
    }
  }

  private applyFilter(): void {
    const all: Array<DirEntry> = [];
    const search: string = this.searchText.toLowerCase();
    for (let i = 0; i < this.result.entries.length; i++) {
      const entry: DirEntry = this.result.entries[i];
      if (search.length > 0 && entry.relativePath.toLowerCase().indexOf(search) < 0) {
        continue;
      }
      if (!this.matchesFilter(entry.status)) {
        continue;
      }
      all.push(entry);
    }
    this.totalFiltered = all.length;
    this.filtered = all.length > this.listLimit ? all.slice(0, this.listLimit) : all;
    // 目录树只包含当前筛选/搜索命中的文件，目录行数量也随之汇总。
    this.treeRows = DirTreeBuilder.build(this.filtered, this.collapsedPaths);
  }

  /** 筛选或搜索变化时展开所有目录，避免命中的文件被折叠的父目录挡住。 */
  private resetTreeExpansion(): void {
    this.collapsedPaths = [];
  }

  private toggleFolder(row: DirTreeRow): void {
    if (!row.isFolder) {
      return;
    }
    const index: number = this.collapsedPaths.indexOf(row.path);
    const next: Array<string> = this.collapsedPaths.slice();
    if (index >= 0) {
      next.splice(index, 1);
    } else {
      next.push(row.path);
    }
    this.collapsedPaths = next;
    this.treeRows = DirTreeBuilder.build(this.filtered, this.collapsedPaths);
  }

  private matchesFilter(status: EntryStatus): boolean {
    if (this.filter === 0) {
      return true;
    }
    if (this.filter === 1) {
      return status === EntryStatus.Added || status === EntryStatus.Removed ||
        status === EntryStatus.Modified;
    }
    if (this.filter === 2) {
      return status === EntryStatus.Added;
    }
    if (this.filter === 3) {
      return status === EntryStatus.Removed;
    }
    if (this.filter === 4) {
      return status === EntryStatus.Modified;
    }
    if (this.filter === 5) {
      return status === EntryStatus.Identical;
    }
    return status === EntryStatus.Unknown;
  }

  private filterCount(value: number): number {
    if (value === 0) {
      return this.result.total;
    }
    if (value === 1) {
      return this.result.changed;
    }
    if (value === 2) {
      return this.result.added;
    }
    if (value === 3) {
      return this.result.removed;
    }
    if (value === 4) {
      return this.result.modified;
    }
    if (value === 5) {
      return this.result.identical;
    }
    return this.result.unknown;
  }

  private statusColor(status: EntryStatus): string {
    if (status === EntryStatus.Added) {
      return AppTheme.addedText;
    }
    if (status === EntryStatus.Removed) {
      return AppTheme.removedText;
    }
    if (status === EntryStatus.Modified) {
      return AppTheme.modifiedText;
    }
    if (status === EntryStatus.Unknown) {
      return AppTheme.textDim;
    }
    return AppTheme.textFaint;
  }

  private statusBg(status: EntryStatus): string {
    if (status === EntryStatus.Added) {
      return AppTheme.addedBg;
    }
    if (status === EntryStatus.Removed) {
      return AppTheme.removedBg;
    }
    if (status === EntryStatus.Modified) {
      return AppTheme.modifiedLeftBg;
    }
    return AppTheme.bgHover;
  }

  private async openEntry(entry: DirEntry): Promise<void> {
    if (this.openingPath.length > 0) {
      return;
    }
    if (this.copyBusy()) {
      // 目录正在刷新或复制时结果行马上会变化，这里给出提示而不是静默忽略点击。
      this.operationError = false;
      this.operationNotice = '目录正在刷新，请稍后再打开文件。';
      return;
    }
    this.openingPath = entry.relativePath;
    try {
      await delay(10);
      const diff: FileDiff = FileService.diffFiles(entry.leftPath, entry.rightPath,
        entry.relativePath, entry.relativePath);
      diff.fromDirectory = true;
      if (this.result.leftRoot.length > 0) {
        diff.leftDetail = `${diff.leftDetail} · ${this.result.leftRoot}`;
      }
      if (this.result.rightRoot.length > 0) {
        diff.rightDetail = `${diff.rightDetail} · ${this.result.rightRoot}`;
      }
      // 从目录结果打开的文件不写入历史，历史只保留这次目录比较本身。
      this.openingPath = '';
      this.onCompared(diff);
    } catch (e) {
      this.openingPath = '';
      const error = e as BusinessError;
      this.operationError = true;
      this.operationNotice = `打开文件失败：${error.message}`;
    }
  }

  private copyBusy(): boolean {
    return this.copyingPath.length > 0 || this.scanning;
  }

  private isCopyable(entry: DirEntry): boolean {
    if (entry.status === EntryStatus.Added) {
      return entry.rightPath.length > 0;
    }
    if (entry.status === EntryStatus.Removed) {
      return entry.leftPath.length > 0;
    }
    if (entry.status === EntryStatus.Modified) {
      return entry.leftPath.length > 0 && entry.rightPath.length > 0;
    }
    return false;
  }

  private copySourcePath(entry: DirEntry, toLeft: boolean): string {
    return toLeft ? entry.rightPath : entry.leftPath;
  }

  private copyTargetPath(entry: DirEntry, toLeft: boolean): string {
    if (toLeft) {
      return entry.leftPath.length > 0 ? entry.leftPath :
        Format.joinPath(this.result.leftRootPath, entry.relativePath);
    }
    return entry.rightPath.length > 0 ? entry.rightPath :
      Format.joinPath(this.result.rightRootPath, entry.relativePath);
  }

  private async confirmCopyEntry(entry: DirEntry, toLeft: boolean): Promise<void> {
    if (this.copyBusy() || !this.isCopyable(entry)) {
      return;
    }
    const source: string = this.copySourcePath(entry, toLeft);
    const target: string = this.copyTargetPath(entry, toLeft);
    if (source.length === 0 || target.length === 0) {
      this.operationError = true;
      this.operationNotice = '无法确定源文件或目标路径，请重新比较目录。';
      return;
    }
    const exists: boolean = FileService.exists(target);
    try {
      const result = await this.getUIContext().getPromptAction().showDialog({
        title: toLeft ? '复制到左侧' : '复制到右侧',
        message: `将${toLeft ? '右侧' : '左侧'}的“${entry.relativePath}”` +
          `${exists ? '覆盖到' : '复制到'}${toLeft ? '左侧' : '右侧'}？`,
        buttons: [
          { text: '取消', color: AppTheme.textDim },
          { text: exists ? '覆盖' : '复制', color: exists ? AppTheme.removedText : AppTheme.accent }
        ]
      });
      if (result.index !== 1) {
        return;
      }
    } catch (e) {
      return;
    }
    if (this.copyBusy()) {
      this.operationError = true;
      this.operationNotice = '目录正在刷新，请稍后再复制。';
      return;
    }
    await this.copyEntry(entry, source, target, toLeft);
  }

  private async copyEntry(entry: DirEntry, source: string, target: string,
    toLeft: boolean): Promise<void> {
    this.copyingPath = entry.relativePath;
    this.operationNotice = '';
    await delay(10);
    const error: string = await FileService.copyFile(source, target);
    if (error.length > 0) {
      this.copyingPath = '';
      this.operationError = true;
      this.operationNotice = `复制失败：${error}`;
      return;
    }
    const refreshed: boolean = await this.refreshResult();
    this.copyingPath = '';
    if (refreshed) {
      this.operationError = false;
      this.operationNotice = `已复制 ${entry.relativePath} 到${toLeft ? '左侧' : '右侧'}。`;
    }
  }

  private async refreshResult(): Promise<boolean> {
    if (this.leftUri.length === 0 || this.rightUri.length === 0) {
      return false;
    }
    this.scanning = true;
    this.operationNotice = '';
    this.operationError = false;
    try {
      const result: DirCompareResult = await DirectoryCompareEngine.compare(
        this.leftUri, this.rightUri, this.leftName, this.rightName);
      if (result.error.length > 0) {
        this.operationError = true;
        this.operationNotice = `刷新比较结果失败：${result.error}`;
        return false;
      }
      this.result = result;
      this.applyFilter();
      return true;
    } catch (e) {
      const error = e as BusinessError;
      this.operationError = true;
      this.operationNotice = `刷新比较结果失败：${error.message}`;
      return false;
    } finally {
      this.scanning = false;
      if (this.pendingExternalRefresh) {
        this.pendingExternalRefresh = false;
        this.refreshResult();
      }
    }
  }

  build() {
    Column() {
      if (this.hasResult) {
        this.resultView()
      } else {
        this.setupView()
      }
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  setupView() {
    Scroll() {
      Column({ space: 16 }) {
        this.hero()
        if (this.errorText.length > 0) {
          this.errorBanner()
        }
        Row({ space: 10 }) {
          this.folderCard(true)
          this.folderCard(false)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Row({ space: 10 }) {
          Button(this.scanning ? '正在扫描…' : '开始比较')
            .layoutWeight(1)
            .height(44)
            .fontSize(14)
            .fontColor('#FFFFFF')
            .backgroundColor(this.leftUri.length > 0 && this.rightUri.length > 0 && !this.busy ?
              AppTheme.accent : AppTheme.bgHover)
            .enabled(this.leftUri.length > 0 && this.rightUri.length > 0 && !this.busy && !this.scanning)
            .borderRadius(9)
            .onClick(() => {
              this.compare();
            })
          Button('交换')
            .width(78)
            .height(44)
            .fontSize(13)
            .fontColor(AppTheme.text)
            .backgroundColor(AppTheme.bgPanel)
            .opacity(this.busy || this.scanning ? 0.45 : 1)
            .enabled(!this.busy && !this.scanning)
            .borderRadius(9)
            .onClick(() => {
              const leftUri: string = this.leftUri;
              const leftName: string = this.leftName;
              this.leftUri = this.rightUri;
              this.leftName = this.rightName;
              this.rightUri = leftUri;
              this.rightName = leftName;
            })
        }
        .width('100%')

        this.tips()
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 18, bottom: 28 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
  }

  @Builder
  hero() {
    Row({ space: 14 }) {
      Text('⊞')
        .fontSize(28)
        .fontColor('#FFFFFF')
        .width(58)
        .height(58)
        .textAlign(TextAlign.Center)
        .borderRadius(16)
        .linearGradient({
          angle: 135,
          colors: [['#5A2E31', 0.0], ['#8B3A40', 1.0]]
        })
      Column({ space: 4 }) {
        Text('目录比较')
          .fontSize(19)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppTheme.text)
        Text('按相对路径对齐文件，快速定位新增、删除与修改')
          .fontSize(12)
          .fontColor(AppTheme.textDim)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
  }

  @Builder
  folderCard(left: boolean) {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text(left ? 'A' : 'B')
          .fontSize(12)
          .fontWeight(FontWeight.Bold)
          .fontColor(left ? '#FFFFFF' : AppTheme.text)
          .width(24)
          .height(24)
          .textAlign(TextAlign.Center)
          .borderRadius(6)
          .backgroundColor(left ? AppTheme.accent : AppTheme.bgHover)
        Text(left ? '左侧文件夹' : '右侧文件夹')
          .fontSize(11)
          .fontColor(AppTheme.textDim)
        Blank()
        Text('选择')
          .fontSize(11)
          .fontColor(AppTheme.accent)
      }
      .width('100%')

      Blank()

      Text(left ?
        (this.leftName.length > 0 ? this.leftName : '点击选择文件夹') :
        (this.rightName.length > 0 ? this.rightName : '点击选择文件夹'))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(left ?
          (this.leftName.length > 0 ? AppTheme.text : AppTheme.textFaint) :
          (this.rightName.length > 0 ? AppTheme.text : AppTheme.textFaint))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      Text(left ?
        (this.leftName.length > 0 ? '已选择文件夹' : '需要文件夹读取权限') :
        (this.rightName.length > 0 ? '已选择文件夹' : '需要文件夹读取权限'))
        .fontSize(10)
        .fontColor(AppTheme.textFaint)
        .maxLines(1)
        .width('100%')
    }
    .layoutWeight(1)
    .height(146)
    .padding(14)
    .backgroundColor(AppTheme.bgElevated)
    .borderRadius(12)
    .border({
      width: 1,
      color: left ?
        (this.leftName.length > 0 ? AppTheme.accentDim : AppTheme.border) :
        (this.rightName.length > 0 ? AppTheme.accentDim : AppTheme.border)
    })
    .opacity(this.busy || this.scanning ? 0.6 : 1)
    .enabled(!this.busy && !this.scanning)
    .onClick(() => {
      if (left) {
        this.chooseLeft();
      } else {
        this.chooseRight();
      }
    })
  }

  @Builder
  tips() {
    Column({ space: 8 }) {
      Text('目录比较规则')
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor(AppTheme.textDim)
      this.tipRow('递归扫描两个文件夹，并按相对路径一一对应')
      this.tipRow('先比较文件大小，大小相同时逐字节比较内容')
      this.tipRow('结果按目录层次显示，点击目录可折叠；点击文件进入差异视图，每次打开都会新增一个对比标签')
      this.tipRow('变更行右侧的 ← / → 可将该文件复制到另一侧')
      this.tipRow('默认最多比较 4000 个文件，避免超大目录拖慢应用')
    }
    .width('100%')
    .padding(14)
    .backgroundColor(AppTheme.bgElevated)
    .borderRadius(12)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  tipRow(text: string) {
    Row({ space: 8 }) {
      Text('·')
        .fontSize(14)
        .fontColor(AppTheme.accent)
      Text(text)
        .fontSize(11)
        .fontColor(AppTheme.textDim)
        .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
  }

  @Builder
  errorBanner() {
    Row({ space: 8 }) {
      Text('!')
        .fontSize(11)
        .fontWeight(FontWeight.Bold)
        .fontColor(AppTheme.removedText)
        .width(18)
        .height(18)
        .textAlign(TextAlign.Center)
        .borderRadius(9)
        .backgroundColor(AppTheme.removedBg)
      Text(this.errorText)
        .fontSize(11)
        .fontColor(AppTheme.removedText)
        .layoutWeight(1)
    }
    .width('100%')
    .padding(10)
    .backgroundColor(AppTheme.removedBg)
    .borderRadius(8)
  }

  @Builder
  resultView() {
    Column({ space: 0 }) {
      this.resultHeader()
      if (this.result.warning.length > 0) {
        this.notice(this.result.warning)
      }
      if (this.operationNotice.length > 0) {
        this.operationBanner()
      }
      this.summary()
      this.filterBar()
      this.searchBar()
      if (this.result.changed > 0) {
        Text('提示：点击行末 ← / → 可将该文件复制到另一侧')
          .fontSize(9)
          .fontColor(AppTheme.textFaint)
          .width('100%')
          .padding({ left: 12, right: 12, bottom: 5 })
      }
      if (this.totalFiltered > this.filtered.length) {
        this.notice(`匹配 ${this.totalFiltered} 个文件，仅显示前 ${this.filtered.length} 个。`)
      }
      if (this.filtered.length === 0) {
        Column({ space: 10 }) {
          Text('∅')
            .fontSize(38)
            .fontColor(AppTheme.textFaint)
          Text('没有匹配的文件')
            .fontSize(13)
            .fontColor(AppTheme.textDim)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: 0 }) {
          ForEach(this.treeRows, (row: DirTreeRow) => {
            ListItem() {
              this.treeRow(row)
            }
          }, (row: DirTreeRow) => row.id)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring)
      }
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  resultHeader() {
    Row({ space: 10 }) {
      Text('‹')
        .fontSize(24)
        .fontColor(AppTheme.text)
        .width(34)
        .height(34)
        .textAlign(TextAlign.Center)
        .borderRadius(17)
        .backgroundColor(AppTheme.bgPanel)
        .opacity(this.copyBusy() ? 0.45 : 1)
        .enabled(!this.copyBusy())
        .onClick(() => {
          this.hasResult = false;
        })
      Column({ space: 3 }) {
        Row({ space: 6 }) {
          Text(this.result.leftRoot)
            .fontSize(12)
            .fontColor(AppTheme.text)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('↔')
            .fontSize(11)
            .fontColor(AppTheme.textFaint)
          Text(this.result.rightRoot)
            .fontSize(12)
            .fontColor(AppTheme.text)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        Text(`${this.result.total} 个文件 · ${this.result.changed} 处差异` +
          `${this.scanning ? ' · 正在刷新…' : ''}`)
          .fontSize(10)
          .fontColor(this.scanning ? AppTheme.accent : AppTheme.textDim)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Text('重新选择')
        .fontSize(11)
        .fontColor(AppTheme.accent)
        .padding({ left: 8, right: 8, top: 5, bottom: 5 })
        .backgroundColor(AppTheme.accentSoft)
        .borderRadius(6)
        .opacity(this.copyBusy() ? 0.45 : 1)
        .enabled(!this.copyBusy())
        .onClick(() => {
          this.hasResult = false;
        })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 10, bottom: 8 })
  }

  @Builder
  notice(text: string) {
    Row({ space: 6 }) {
      Text('!')
        .fontSize(10)
        .fontWeight(FontWeight.Bold)
        .fontColor(AppTheme.modifiedText)
      Text(text)
        .fontSize(10)
        .fontColor(AppTheme.modifiedText)
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
    .backgroundColor(AppTheme.modifiedLeftBg)
  }

  @Builder
  operationBanner() {
    Row({ space: 6 }) {
      Text(this.operationError ? '!' : '✓')
        .fontSize(10)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.operationError ? AppTheme.removedText : AppTheme.addedText)
      Text(this.operationNotice)
        .fontSize(10)
        .fontColor(this.operationError ? AppTheme.removedText : AppTheme.addedText)
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
    .backgroundColor(this.operationError ? AppTheme.removedBg : AppTheme.addedBg)
  }

  @Builder
  summary() {
    Row({ space: 8 }) {
      this.statCard('新增', this.result.added, AppTheme.addedText, AppTheme.addedBg)
      this.statCard('删除', this.result.removed, AppTheme.removedText, AppTheme.removedBg)
      this.statCard('修改', this.result.modified, AppTheme.modifiedText, AppTheme.modifiedLeftBg)
      this.statCard('相同', this.result.identical, AppTheme.textFaint, AppTheme.bgElevated)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 4, bottom: 8 })
  }

  @Builder
  statCard(label: string, value: number, color: string, bg: string) {
    Column({ space: 2 }) {
      Text(`${value}`)
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor(color)
      Text(label)
        .fontSize(10)
        .fontColor(AppTheme.textDim)
    }
    .layoutWeight(1)
    .height(50)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(bg)
    .borderRadius(8)
  }

  @Builder
  filterBar() {
    Scroll() {
      Row({ space: 6 }) {
        this.filterChip(0, '全部')
        this.filterChip(1, '变更')
        this.filterChip(2, '新增')
        this.filterChip(3, '删除')
        this.filterChip(4, '修改')
        this.filterChip(5, '相同')
        this.filterChip(6, '未比较')
      }
      .padding({ left: 12, right: 12 })
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
    .height(38)
  }

  @Builder
  filterChip(value: number, label: string) {
    Text(`${label} ${this.filterCount(value)}`)
      .fontSize(11)
      .fontColor(this.filter === value ? '#FFFFFF' : AppTheme.textDim)
      .padding({ left: 10, right: 10, top: 6, bottom: 6 })
      .backgroundColor(this.filter === value ? AppTheme.accent : AppTheme.bgInput)
      .borderRadius(6)
      .onClick(() => {
        this.filter = value;
        this.resetTreeExpansion();
        this.applyFilter();
      })
  }

  @Builder
  searchBar() {
    Row({ space: 8 }) {
      Text('⌕')
        .fontSize(16)
        .fontColor(AppTheme.textFaint)
      TextInput({ placeholder: '按路径搜索…', text: this.searchText })
        .layoutWeight(1)
        .height(34)
        .fontSize(12)
        .fontColor(AppTheme.text)
        .placeholderColor(AppTheme.textFaint)
        .backgroundColor('#00000000')
        .padding(0)
        .onChange((value: string) => {
          this.searchText = value;
          this.resetTreeExpansion();
          this.applyFilter();
        })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 2, bottom: 6 })
    .backgroundColor(AppTheme.bg)
  }

  @Builder
  treeRow(row: DirTreeRow) {
    if (row.isFolder) {
      this.folderRow(row)
    } else {
      this.fileRow(row)
    }
  }

  @Builder
  folderRow(row: DirTreeRow) {
    Column() {
      Row({ space: 8 }) {
        Text(row.expanded ? '▾' : '▸')
          .fontSize(11)
          .fontColor(AppTheme.textDim)
          .width(14)
          .textAlign(TextAlign.Center)
        Text(row.name)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppTheme.text)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        this.folderCounts(row)
      }
      .width('100%')
      .padding({ left: 12 + row.depth * 16, right: 12, top: 8, bottom: 8 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor(AppTheme.bgElevated)
      .onClick(() => {
        this.toggleFolder(row);
      })
      Divider()
        .color(AppTheme.border)
        .strokeWidth(1)
    }
    .width('100%')
  }

  @Builder
  folderCounts(row: DirTreeRow) {
    Row({ space: 6 }) {
      if (row.added > 0) {
        Text(`+${row.added}`)
          .fontSize(10)
          .fontColor(AppTheme.addedText)
      }
      if (row.removed > 0) {
        Text(`−${row.removed}`)
          .fontSize(10)
          .fontColor(AppTheme.removedText)
      }
      if (row.modified > 0) {
        Text(`≠${row.modified}`)
          .fontSize(10)
          .fontColor(AppTheme.modifiedText)
      }
      if (row.changed === 0) {
        Text('无差异')
          .fontSize(10)
          .fontColor(AppTheme.textFaint)
      }
    }
  }

  @Builder
  fileRow(row: DirTreeRow) {
    Column() {
      Row({ space: 0 }) {
        Row({ space: 10 }) {
          Text(row.entry.statusGlyph)
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.statusColor(row.entry.status))
            .width(26)
            .height(26)
            .textAlign(TextAlign.Center)
            .borderRadius(6)
            .backgroundColor(this.statusBg(row.entry.status))
          Column({ space: 2 }) {
            Text(row.name)
              .fontSize(12)
              .fontColor(AppTheme.text)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
            Text(`${row.entry.statusLabel} · ${row.entry.note}`)
              .fontSize(10)
              .fontColor(this.statusColor(row.entry.status))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          Text(this.openingPath === row.entry.relativePath ? '…' : '›')
            .fontSize(17)
            .fontColor(AppTheme.textFaint)
        }
        .layoutWeight(1)
        .padding({ left: 12 + row.depth * 16, right: 8, top: 8, bottom: 8 })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.openEntry(row.entry);
        })

        if (this.isCopyable(row.entry)) {
          this.copyActions(row.entry)
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      Divider()
        .color(AppTheme.border)
        .strokeWidth(1)
    }
    .width('100%')
  }

  @Builder
  copyActions(entry: DirEntry) {
    Row({ space: 5 }) {
      if (entry.status === EntryStatus.Added || entry.status === EntryStatus.Modified) {
        this.copyButton(entry, true)
      }
      if (entry.status === EntryStatus.Removed || entry.status === EntryStatus.Modified) {
        this.copyButton(entry, false)
      }
    }
    .padding({ right: 10 })
  }

  @Builder
  copyButton(entry: DirEntry, toLeft: boolean) {
    Text(this.copyingPath === entry.relativePath ? '…' : (toLeft ? '←' : '→'))
      .fontSize(14)
      .fontWeight(FontWeight.Medium)
      .fontColor(AppTheme.accent)
      .width(34)
      .height(30)
      .textAlign(TextAlign.Center)
      .backgroundColor(AppTheme.accentSoft)
      .borderRadius(6)
      .opacity(this.copyBusy() ? 0.45 : 1)
      .enabled(!this.copyBusy())
      .onClick(() => {
        this.confirmCopyEntry(entry, toLeft);
      })
  }
}
