/// 一条斜杠命令（对应内核 `commands/list` 的 items[]）。
///
/// 原版 `CommandDescriptor` 的客户端子集：菜单只需要名字、标题、说明、
/// 是否接受参数，以及用于过滤的别名表。
class SlashCommand {
  const SlashCommand({
    required this.name,
    required this.title,
    required this.description,
    this.aliases = const [],
    this.takesArgument = false,
  });

  /// 英文拼写（不带斜杠），如 `goal`。
  final String name;

  /// 菜单显示标题，如「目标」。
  final String title;

  final String description;

  /// 别名（中文拼写等），参与输入过滤。
  final List<String> aliases;

  /// 是否接受参数：`true` 时选中后补一个空格并保持焦点。
  final bool takesArgument;

  /// 是否匹配当前输入（`/` 之后的部分）。
  ///
  /// 原版匹配规则：名字或别名以输入为前缀（不区分大小写）。
  bool matches(String query) {
    if (query.isEmpty) return true;
    final q = query.toLowerCase();
    if (name.toLowerCase().startsWith(q)) return true;
    for (final a in aliases) {
      if (a.toLowerCase().startsWith(q)) return true;
    }
    return false;
  }

  factory SlashCommand.fromJson(Map<String, dynamic> json) {
    final rawAliases = json['aliases'];
    return SlashCommand(
      name: json['name'] as String? ?? '',
      title: json['title'] as String? ?? json['name'] as String? ?? '',
      description: json['description'] as String? ?? '',
      aliases: rawAliases is List
          ? rawAliases.whereType<String>().toList(growable: false)
          : const [],
      takesArgument: json['takesArgument'] == true,
    );
  }
}
