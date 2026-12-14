import 'package:dsh_flutter/ui/plugin_install_terminal.dart';
import 'package:dsh_flutter/ui/plugin_registry_picker.dart';
import 'package:dsh_flutter/ui/plugin_removal_dialog.dart';
import 'package:dsh_flutter/ui/preset_guide_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('terminalLines（TerminalBlock maxLines，TSX:844-845）', () {
    test('空输出没有行', () {
      final TerminalLines lines = terminalLines('');
      expect(lines.visible, isEmpty);
      expect(lines.collapsed, isFalse);
    });

    test('不超过 2×maxLines 时全展开', () {
      final String output = List<String>.generate(24, (int i) => 'line $i').join('\n');
      final TerminalLines lines = terminalLines(output, maxLines: 12);
      expect(lines.collapsed, isFalse);
      expect(lines.visible, hasLength(24));
      expect(lines.hidden, 0);
    });

    test('超过 2×maxLines 时留首尾各 6 行、折叠其余', () {
      final String output = List<String>.generate(30, (int i) => 'line $i').join('\n');
      final TerminalLines lines = terminalLines(output, maxLines: 12);
      expect(lines.collapsed, isTrue);
      expect(lines.head, hasLength(6));
      expect(lines.tail, hasLength(6));
      expect(lines.hidden, 18);
      expect(lines.head.first, 'line 0');
      expect(lines.tail.last, 'line 29');
    });

    test('末尾换行不算额外一行', () {
      final String output = List<String>.generate(25, (int i) => 'l$i').join('\n') + '\n';
      final TerminalLines lines = terminalLines(output, maxLines: 12);
      expect(lines.collapsed, isTrue);
      expect(lines.hidden, 13);
    });
  });

  group('状态与退出码（terminalLabels，locales.ts:244-257）', () {
    const InstallRun running = InstallRun(jobId: 'j', command: 'pnpm add x', output: 'a');
    const InstallRun ok = InstallRun(jobId: 'j', command: 'pnpm add x', output: 'a', exitCode: 0);
    const InstallRun bad = InstallRun(jobId: 'j', command: 'pnpm add x', output: 'a', exitCode: 1);
    const InstallRun killed =
        InstallRun(jobId: 'j', command: 'pnpm add x', output: 'a', running: false);

    test('运行中 / 已完成 / 失败 三态', () {
      expect(terminalStatusText(running), '运行中');
      expect(terminalStatusText(ok), '已完成');
      expect(terminalStatusText(bad), '失败');
      expect(terminalStatusText(killed), '失败');
    });

    test('退出码 / 未正常退出 / 运行中不画退出码', () {
      expect(terminalExitText(running), '');
      expect(terminalExitText(ok), '退出码 0');
      expect(terminalExitText(bad), '退出码 1');
      expect(terminalExitText(killed), '未正常退出');
    });

    test('本内核没有运行证据时不给终端块', () {
      expect(installTerminalOf(null), isNull);
      expect(installTerminalOf(const InstallRun(jobId: 'j')), isNull);
      final InstallTerminalView? view = installTerminalOf(bad);
      expect(view, isNotNull);
      expect(view!.status, '失败');
      expect(view.lines.visible, <String>['a']);
      expect(view.cwd, isNull);
    });

    test('文案模板', () {
      expect(InstallTerminalCopy.commandLine(3), '命令第 3 行');
      expect(InstallTerminalCopy.expand(7), '… 其余 7 行');
      expect(InstallTerminalCopy.expandAria(2), '展开其余 2 行输出');
    });
  });
  group('注册源（registry.ts:28-37 / presentation.ts:29-46）', () {
    test('规范化：小写主机 + 结尾斜杠', () {
      expect(normalizeRegistryUrl('https://Registry.NPMJS.org'), 'https://registry.npmjs.org/');
      expect(normalizeRegistryUrl('https://npm.example.com/api'), 'https://npm.example.com/api/');
      expect(normalizeRegistryUrl('https://npm.example.com/'), 'https://npm.example.com/');
      // 非法地址原样返回（不抛）。
      expect(normalizeRegistryUrl('not a url'), 'not a url');
    });

    test('已知源按名字、其余按主机', () {
      expect(registryText(null).name, '默认安装源');
      expect(registryText('https://registry.npmjs.org/').name, 'npm 官方源');
      expect(registryText('https://registry.npmmirror.com/').name, '中国大陆镜像源');
      expect(registryText('https://npm.example.com/').name, 'npm.example.com');
      expect(registryText(null, resolved: 'https://registry.npmmirror.com/').name, '中国大陆镜像源');
    });

    test('自定义地址校验', () {
      expect(isValidRegistryUrl('https://npm.example.com/'), isTrue);
      expect(isValidRegistryUrl('http://10.0.0.1/'), isTrue);
      expect(isValidRegistryUrl('npm.example.com'), isFalse);
      expect(isValidRegistryUrl(''), isFalse);
    });

    test('可选项去重（offeredRegistries）', () {
      final List<String?> offered = offeredRegistries(
        registries: <String?>['https://registry.npmjs.org/', 'https://registry.npmjs.org', null],
      );
      // 规范化后两个 npm 官方源算一个。
      expect(offered, hasLength(2));
    });

    test('选中项标题', () {
      expect(registryChoiceTitle(const RegistryChoice.offered(null)), '默认安装源');
      expect(
        registryChoiceTitle(const RegistryChoice.offered('https://registry.npmjs.org/')),
        'npm 官方源',
      );
      expect(registryChoiceTitle(const RegistryChoice.custom('https://x.example/')), '自定义地址');
    });

    test('文案逐字', () {
      expect(RegistryCopy.legend, '从哪个 npm 源下载插件');
      expect(RegistryCopy.customInvalid, '请输入以 http:// 或 https:// 开头的地址');
      expect(RegistryCopy.official, 'npm 官方源');
    });
  });
  group('步骤条（原版 STEP_ORDER 三态）', () {
    test('卸载一步、替换三步', () {
      expect(PluginRemovalSteps.uninstallOnly(), hasLength(1));
      expect(PluginRemovalSteps.replace(), hasLength(3));
      expect(PluginRemovalSteps.replace().last.label, '正在恢复原版本');
    });

    test('推进：前面 done、当前 active / failed、后面 pending', () {
      final List<PluginStep> steps = advanceStep(
        PluginRemovalSteps.replace(),
        1,
        PluginStepStatus.active,
      );
      expect(steps[0].status, PluginStepStatus.done);
      expect(steps[1].status, PluginStepStatus.active);
      expect(steps[2].status, PluginStepStatus.pending);
      final List<PluginStep> failed = advanceStep(steps, 1, PluginStepStatus.failed);
      expect(failed[1].status, PluginStepStatus.failed);
      expect(advanceStep(steps, 9, PluginStepStatus.done), same(steps));
    });
  });

  group('预设指南（guide-locales.ts:81-154）', () {
    test('四档都有 name/intro/explanation/usage', () {
      expect(kPresetGuides.keys.toList(), <String>['standard', 'ptc', 'minimal', 'cordis']);
      for (final PresetGuide guide in kPresetGuides.values) {
        expect(guide.name, isNotEmpty);
        expect(guide.intro, isNotEmpty);
        expect(guide.explanation, startsWith('### '));
        expect(guide.usage, startsWith('### '));
      }
    });

    test('名字与首段逐字', () {
      expect(kPresetGuides['standard']!.name, '标准模式');
      expect(
        kPresetGuides['standard']!.intro,
        '新建任务时选择「标准模式」，说明要完成什么、相关文件在哪里，以及怎样判断任务完成。',
      );
      expect(kPresetGuides['cordis']!.name, '创造模式');
      expect(kPresetGuides['minimal']!.name, '极简模式');
      expect(kPresetGuides['ptc']!.name, 'PTC 模式');
    });

    test('未知 id 与非 system 来源没有指南', () {
      expect(presetGuideOf('standard'), isNotNull);
      expect(presetGuideOf('nope'), isNull);
      expect(presetGuideOf('standard', trust: 'user'), isNull);
    });

    test('splitGuideSections 按 ### 切段', () {
      final List<GuideSection> sections =
          splitGuideSections('### 甲\n正文甲\n\n### 乙\n正文乙');
      expect(sections, hasLength(2));
      expect(sections[0].title, '甲');
      // split(/(?=^### )/m) 会把 '### 甲' 之后的换行留在本段末尾，原版同此。
      expect(sections[0].body.trim(), '正文甲');
      expect(sections[1].title, '乙');
      expect(splitGuideSections('没有标题的一段'), hasLength(1));
      expect(
        splitGuideSections(kPresetGuides['standard']!.usage).length,
        2,
      );
    });

    test('固定文案', () {
      expect(PresetGuideCopy.modeExplanation, '模式说明');
      expect(PresetGuideCopy.howToUse, '如何使用');
      expect(PresetGuideCopy.guideExampleTask, '示例任务');
    });
  });
}