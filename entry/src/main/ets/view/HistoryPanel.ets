import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppTheme } from '../common/Theme';
import { FileDiff } from '../model/DiffModels';
import { HistoryKind, HistoryRecord } from '../model/HistoryModels';
import { FileService, delay } from '../core/FileService';
import { HistoryService } from '../core/HistoryService';
import { PersistPermission } from '../core/PersistPermission';

/**
 * 最近的比较记录。文件重新打开时会再次读取原文件，
 * 文本记录在大小允许时保存原文，目录记录会重新扫描。
 */
@Component
export struct HistoryPanel {
  @StorageLink('historyVersion') @Watch('onVersionChanged') historyVersion: number = 0;
  @Prop @Watch('onActiveChanged') active: boolean = false;
  @State records: Array<HistoryRecord> = [];
  @State busyId: string = '';
  @State errorText: string = '';
  @State clearArmed: boolean = false;

  onCompared: (diff: FileDiff) => void = () => {};
  onOpenDirectory: (record: HistoryRecord) => void = () => {};

  aboutToAppear(): void {
    if (this.active) {
      this.reload();
    }
  }

  private onVersionChanged(): void {
    if (this.active) {
      this.reload();
    }
  }

  private onActiveChanged(): void {
    if (this.active) {
      this.reload();
    }
  }

  private reload(): void {
    this.records = HistoryService.load();
  }

  private async openRecord(record: HistoryRecord): Promise<void> {
    if (this.busyId.length > 0) {
      return;
    }
    this.errorText = '';
    if (!record.reopenable) {
      this.errorText = '该文本记录超过保存上限，没有保存原文，无法重新打开。';
      return;
    }
    if (record.kind === HistoryKind.Directory) {
      this.onOpenDirectory(record);
      return;
    }
    if (record.kind === HistoryKind.File &&
      record.leftRef.length === 0 && record.rightRef.length === 0) {
      this.errorText = '该记录缺少可重新打开的文件路径。';
      return;
    }

    this.busyId = record.id;
    await delay(10);
    try {
      if (record.kind === HistoryKind.Text) {
        const context = this.getUIContext().getHostContext() as common.Context;
        const diff: FileDiff = FileService.diffTextsAsFiles(context, record.leftText,
          record.rightText, record.leftLabel, record.rightLabel);
        HistoryService.addText(diff, record.leftText, record.rightText);
        this.busyId = '';
        this.onCompared(diff);
        return;
      }

      // 应用或设备重启后，URI 的持久化授权还没有加载到内存，先激活再读取。
      await PersistPermission.activate([record.leftRef, record.rightRef]);
      if (record.leftRef.length > 0 && FileService.statSize(record.leftRef) < 0) {
        this.errorText = '左侧文件已无法访问：文件可能被移动，或授权已失效，请回到“文件比较”重新选择并比较一次。';
        this.busyId = '';
        return;
      }
      if (record.rightRef.length > 0 && FileService.statSize(record.rightRef) < 0) {
        this.errorText = '右侧文件已无法访问：文件可能被移动，或授权已失效，请回到“文件比较”重新选择并比较一次。';
        this.busyId = '';
        return;
      }
      const diff: FileDiff = FileService.diffFiles(record.leftRef, record.rightRef,
        record.leftLabel, record.rightLabel);
      // 空白对比可能只保存了一侧，另一侧当时还没有文件。重新打开时按“未保存”的
      // 空白侧处理，并在再次保存时覆盖这条记录，而不是在历史里新增一条。
      if (record.leftRef.length === 0 || record.rightRef.length === 0) {
        if (record.leftRef.length === 0) {
          diff.scratchLeft = true;
          diff.leftMissing = false;
          diff.leftDetail = '未保存';
          diff.warning = FileService.stripMissingWarning(diff.warning, 0);
        }
        if (record.rightRef.length === 0) {
          diff.scratchRight = true;
          diff.rightMissing = false;
          diff.rightDetail = '未保存';
          diff.warning = FileService.stripMissingWarning(diff.warning, 1);
        }
        diff.blankCompare = true;
      }
      if (diff.message.length > 0 && diff.rows.length === 0 && !diff.isBinary) {
        this.errorText = diff.message;
        this.busyId = '';
        return;
      }
      diff.historyId = HistoryService.addFile(diff, record.leftRef, record.rightRef);
      this.busyId = '';
      this.onCompared(diff);
    } catch (e) {
      const error = e as BusinessError;
      this.errorText = `重新打开失败：${error.message}`;
      this.busyId = '';
    }
  }

  private clearHistory(): void {
    if (!this.clearArmed) {
      this.clearArmed = true;
      return;
    }
    HistoryService.clear();
    this.records = [];
    this.clearArmed = false;
    this.errorText = '';
  }

  private kindColor(record: HistoryRecord): string {
    if (record.kind === HistoryKind.Directory) {
      return AppTheme.addedText;
    }
    if (record.kind === HistoryKind.Text) {
      return AppTheme.modifiedText;
    }
    return AppTheme.accent;
  }

  private kindBg(record: HistoryRecord): string {
    if (record.kind === HistoryKind.Directory) {
      return AppTheme.addedBg;
    }
    if (record.kind === HistoryKind.Text) {
      return AppTheme.modifiedLeftBg;
    }
    return AppTheme.accentSoft;
  }

  private summaryColor(record: HistoryRecord): string {
    if (record.isBinary && !record.binaryEqual) {
      return AppTheme.removedText;
    }
    if (record.added + record.removed + record.modified > 0) {
      return AppTheme.modifiedText;
    }
    return AppTheme.addedText;
  }

  private displayLabel(record: HistoryRecord, left: boolean): string {
    const label: string = left ? record.leftLabel : record.rightLabel;
    const fallback: string = left ? '左侧' : '右侧';
    if (record.kind !== HistoryKind.Text) {
      return label.length > 0 ? label : fallback;
    }
    const generic: string = left ? '左侧文本' : '右侧文本';
    if (label.length > 0 && label !== generic) {
      return label;
    }
    const preview: string = left ? record.leftPreview : record.rightPreview;
    if (preview.length > 0) {
      return preview;
    }
    return label.length > 0 ? label : fallback;
  }

  private pad2(value: number): string {
    return value < 10 ? `0${value}` : `${value}`;
  }

  private formatTime(timestamp: number): string {
    if (timestamp <= 0) {
      return '';
    }
    const now: number = new Date().getTime();
    const delta: number = now - timestamp;
    if (delta >= 0 && delta < 60 * 1000) {
      return '刚刚';
    }
    if (delta >= 0 && delta < 60 * 60 * 1000) {
      return `${Math.max(1, Math.floor(delta / (60 * 1000)))} 分钟前`;
    }
    if (delta >= 0 && delta < 24 * 60 * 60 * 1000) {
      return `${Math.max(1, Math.floor(delta / (60 * 60 * 1000)))} 小时前`;
    }
    const date = new Date(timestamp);
    const today = new Date();
    if (date.getFullYear() === today.getFullYear() &&
      date.getMonth() === today.getMonth() && date.getDate() === today.getDate()) {
      return `今天 ${this.pad2(date.getHours())}:${this.pad2(date.getMinutes())}`;
    }
    if (date.getFullYear() === today.getFullYear()) {
      return `${date.getMonth() + 1}月${date.getDate()}日 ${this.pad2(date.getHours())}:${this.pad2(date.getMinutes())}`;
    }
    return `${date.getFullYear()}/${date.getMonth() + 1}/${date.getDate()}`;
  }

  build() {
    Column({ space: 0 }) {
      this.hero()
      if (this.errorText.length > 0) {
        this.errorBanner()
      }
      if (this.records.length === 0) {
        this.emptyPanel()
      } else {
        this.historyList()
      }
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  hero() {
    Column({ space: 14 }) {
      Row({ space: 14 }) {
        Text('◷')
          .fontSize(28)
          .fontColor('#FFFFFF')
          .width(58)
          .height(58)
          .textAlign(TextAlign.Center)
          .borderRadius(16)
          .linearGradient({
            angle: 135,
            colors: [['#4B3A7A', 0.0], ['#6B4FA8', 1.0]]
          })
        Column({ space: 4 }) {
          Text('历史记录')
            .fontSize(19)
            .fontWeight(FontWeight.Bold)
            .fontColor(AppTheme.text)
          Text(`最近 ${this.records.length} / ${HistoryService.MAX_RECORDS} 次比较 · 保存在本机`)
            .fontSize(11)
            .fontColor(AppTheme.textDim)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        Text(this.clearArmed ? '确认清空' : '清空')
          .fontSize(11)
          .fontColor(this.clearArmed ? AppTheme.removedText : AppTheme.textDim)
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .backgroundColor(this.clearArmed ? AppTheme.removedBg : AppTheme.bgInput)
          .borderRadius(6)
          .onClick(() => {
            this.clearHistory();
          })
      }
      .width('100%')

      if (this.clearArmed) {
        Row({ space: 8 }) {
          Text('再次点击“确认清空”将删除全部历史记录。')
            .fontSize(10)
            .fontColor(AppTheme.removedText)
            .layoutWeight(1)
          Text('取消')
            .fontSize(10)
            .fontColor(AppTheme.textDim)
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .backgroundColor(AppTheme.bgInput)
            .borderRadius(5)
            .onClick(() => {
              this.clearArmed = false;
            })
        }
        .width('100%')
        .padding(10)
        .backgroundColor(AppTheme.removedBg)
        .borderRadius(8)
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 18, bottom: 12 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  historyList() {
    List({ space: 0 }) {
      ForEach(this.records, (record: HistoryRecord) => {
        ListItem() {
          this.recordRow(record)
        }
      }, (record: HistoryRecord) => record.id)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring)
    .cachedCount(8)
  }

  @Builder
  recordRow(record: HistoryRecord) {
    Column() {
      Row({ space: 10 }) {
        Text(record.kindGlyph)
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.kindColor(record))
          .width(30)
          .height(30)
          .textAlign(TextAlign.Center)
          .borderRadius(8)
          .backgroundColor(this.kindBg(record))
        Column({ space: 3 }) {
          Text(`${this.displayLabel(record, true)}  ↔  ${this.displayLabel(record, false)}`)
            .fontSize(12)
            .fontColor(AppTheme.text)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Row({ space: 6 }) {
            Text(record.kindLabel)
              .fontSize(10)
              .fontColor(this.kindColor(record))
            Text(this.formatTime(record.timestamp))
              .fontSize(10)
              .fontColor(AppTheme.textFaint)
            Text(record.summary)
              .fontSize(10)
              .fontColor(this.summaryColor(record))
            if (record.isBinary) {
              Text('二进制')
                .fontSize(9)
                .fontColor(AppTheme.textFaint)
                .padding({ left: 4, right: 4, top: 1, bottom: 1 })
                .backgroundColor(AppTheme.bgHover)
                .borderRadius(3)
            }
          }
          .width('100%')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Text(this.busyId === record.id ? '…' : '›')
          .fontSize(17)
          .fontColor(AppTheme.textFaint)
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 10, bottom: 10 })
      .alignItems(VerticalAlign.Center)
      Divider()
        .color(AppTheme.border)
        .strokeWidth(1)
    }
    .width('100%')
    .onClick(() => {
      this.openRecord(record);
    })
  }

  @Builder
  emptyPanel() {
    Column({ space: 10 }) {
      Text('◷')
        .fontSize(42)
        .fontColor(AppTheme.textFaint)
      Text('暂无历史记录')
        .fontSize(13)
        .fontColor(AppTheme.textDim)
      Text('点击右上角“＋ 新建”开始一次比较，结果会自动保存在这里。')
        .fontSize(11)
        .fontColor(AppTheme.textFaint)
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .padding(24)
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
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    .backgroundColor(AppTheme.removedBg)
  }
}
