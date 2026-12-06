import { FileDiff } from './DiffModels';

/**
 * 差异工作区里的一个对比标签。
 * 用 @Observed 让标签栏订阅 dirty 变化；当前是否激活由 Index 按 activeKey 计算后下发，
 * 因此这里不再保存 active 副本。
 */
@Observed
export class DiffTab {
  key: string = '';
  title: string = '';
  diff: FileDiff = new FileDiff();
  /** 打开这个对比的功能标签（view-0 历史 / view-1 文件比较 / view-2 目录比较）。 */
  origin: string = 'view-0';
  dirty: boolean = false;
}
