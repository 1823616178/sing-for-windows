part of 'portal_account.dart';

class _AccountForm extends StatefulWidget {
  const _AccountForm(this.controller, this.display, this.password);
  final PortalController controller;
  final String display;
  final bool password;
  @override
  State<_AccountForm> createState() => _AccountFormState();
}

class _AccountFormState extends State<_AccountForm> {
  late final _first = TextEditingController(text: widget.display);
  final _next = TextEditingController(), _repeat = TextEditingController();
  bool busy = false;
  String? message;

  @override
  void dispose() {
    _first.dispose();
    _next.dispose();
    _repeat.dispose();
    super.dispose();
  }

  Future<void> save() async {
    if (busy) return;
    if (widget.password) {
      final next = _next.text;
      if (_first.text.isEmpty ||
          next.runes.length < 9 ||
          utf8.encode(next).length > 72) {
        setState(() => message = '请填写原密码，新密码至少 9 个字符，最多 72 个 UTF-8 字节');
        return;
      }
      if (next != _repeat.text) {
        setState(() => message = '两次输入的新密码不一致');
        return;
      }
    } else if (_first.text.trim().runes.length > 64) {
      setState(() => message = '昵称最多 64 个字符');
      return;
    }
    setState(() {
      busy = true;
      message = null;
    });
    try {
      if (widget.password) {
        await widget.controller.password(_first.text, _next.text);
      } else {
        await widget.controller.rename(_first.text.trim());
      }
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context);
      }
    } catch (e) {
      if (!mounted) return;
      if (widget.password) _first.clear();
      setState(() {
        busy = false;
        message = _message(e);
      });
    }
  }

  Widget field(String label, TextEditingController controller) => Padding(
    padding: const EdgeInsets.only(bottom: 14),
    child: TextField(
      enabled: !busy,
      autocorrect: false,
      enableSuggestions: false,
      controller: controller,
      obscureText: widget.password,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        isDense: true,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (widget.password) ...[
        const OrbitBanner(
          tone: OrbitBannerTone.warning,
          message: '修改成功后，所有设备都需要重新登录。已下载的节点配置仍保留。',
        ),
        const SizedBox(height: 16),
        field('原密码', _first),
        field('新密码', _next),
        field('确认新密码', _repeat),
      ] else
        field('昵称（最多 64 个字符）', _first),
      if (message != null)
        OrbitBanner(message: message!, tone: OrbitBannerTone.error),
      OrbitButton(
        label: busy
            ? '正在保存…'
            : widget.password
            ? '确认改密并退出登录'
            : '保存昵称',
        style: OrbitButtonStyle.primary,
        onPressed: busy ? null : save,
      ),
    ],
  );
}

class _Stats extends StatefulWidget {
  const _Stats(this.controller);
  final PortalController controller;
  @override
  State<_Stats> createState() => _StatsState();
}

class _StatsState extends State<_Stats> {
  int days = 7;
  late Future<Map<String, dynamic>> future = widget.controller.statistics(days);
  Widget summary(String title, Map values) {
    final usage = Usage.fromJson(Map<String, dynamic>.from(values));
    final conns = values['conns'];
    return OrbitRowLine(
      showTopBorder: true,
      title: '$title · ${PortalOverview.bytes(usage.total)}',
      subtitle:
          '上传 ${PortalOverview.bytes(usage.up)}  /  下载 ${PortalOverview.bytes(usage.down)}${conns == null ? '' : '  /  $conns 次连接'}',
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          for (final n in [7, 30])
            OrbitButton(
              label: '近 $n 天',
              compact: true,
              style: days == n
                  ? OrbitButtonStyle.primary
                  : OrbitButtonStyle.secondary,
              onPressed: () => setState(() {
                days = n;
                future = widget.controller.statistics(days);
              }),
            ),
        ],
      ),
      const SizedBox(height: 14),
      FutureBuilder<Map<String, dynamic>>(
        future: future,
        builder: (context, s) {
          if (s.connectionState != ConnectionState.done) {
            return const LinearProgressIndicator();
          }
          if (s.hasError) {
            return OrbitBanner(
              message: _message(s.error),
              tone: OrbitBannerTone.warning,
            );
          }
          final data = s.data!;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              summary('当前时段', data['current'] as Map),
              if (data['previous'] is Map)
                summary('上一时段', data['previous'] as Map),
              if (data['partial'] == true) const Text('中心仅保留部分时段的数据'),
              Text(
                data['source'] == 'traffic'
                    ? '中心未提供兼容的统计数据，当前显示流量历史汇总。'
                    : '数据来自中心个人统计，包含今天已入账的流量。',
                style: TextStyle(
                  fontSize: 12,
                  color: context.orbit.textSecondary,
                ),
              ),
            ],
          );
        },
      ),
    ],
  );
}

class _Subscription extends StatefulWidget {
  const _Subscription(this.controller);
  final PortalController controller;
  @override
  State<_Subscription> createState() => _SubscriptionState();
}

class _SubscriptionState extends State<_Subscription> {
  Map<String, dynamic>? info;
  String? message;
  bool busy = false;
  int days = 30;
  String limit = '';
  @override
  void initState() {
    super.initState();
    run('status');
  }

  Future<void> run(String op) async {
    if (busy) return;
    final times = int.tryParse(limit.trim());
    if (op == 'create' &&
        limit.trim().isNotEmpty &&
        (times == null || times < 1 || times > 100000)) {
      setState(() => message = '访问次数应为 1 至 100000，留空表示不限');
      return;
    }
    if (op == 'create' || op == 'revoke') {
      final create = op == 'create';
      final confirmed = await _confirm(
        context,
        create ? '生成新订阅链接？' : '撤销订阅链接？',
        create
            ? '将上传本账号可导出的 Windows 配置至中心 FTP，替换此账号原有链接。持有链接即可下载配置，请妥善保管。'
            : '此链接将立即失效，已下载的配置仍会保留。',
        create ? '确认生成' : '确认撤销',
      );
      if (!mounted || !confirmed) return;
    }
    setState(() {
      busy = true;
      message = null;
    });
    try {
      final result = await widget.controller.link(
        op,
        days: days,
        maxAccess: times,
      );
      if (!mounted) return;
      if (op == 'copy') {
        if (ModalRoute.of(context)?.isCurrent != true) return;
        await Clipboard.setData(
          ClipboardData(text: result['sub_url'] as String),
        );
        message = '已复制订阅链接，请勿分享给他人';
      } else {
        info = result;
      }
    } catch (e) {
      message = e is ClientError ? e.userMessage : '操作未完成，请刷新后重试';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final active = info?['active'] == true;
    final expires = info?['expires_ts'] as int?;
    final count = info?['access_count'] ?? 0;
    final maxCount = info?['max_access_count'] ?? '不限';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OrbitRowLine(
          title: info == null
              ? '订阅状态'
              : active
              ? '订阅已启用'
              : '暂无有效链接',
          subtitle: active
              ? '已访问 $count 次 · 上限 $maxCount'
              : '使用中心 FTP 提供 Windows TUN 配置',
          trailing: OrbitButton(
            label: '刷新',
            compact: true,
            onPressed: busy ? null : () => run('status'),
          ),
        ),
        if (active && expires != null)
          Text(
            '到期 ${PortalOverview.dateText(DateTime.fromMillisecondsSinceEpoch(expires * 1000))}',
          ),
        if (active)
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              OrbitButton(
                label: '复制链接',
                icon: LucideIcons.copy,
                onPressed: busy ? null : () => run('copy'),
              ),
              OrbitButton(
                label: '撤销链接',
                style: OrbitButtonStyle.danger,
                onPressed: busy ? null : () => run('revoke'),
              ),
            ],
          ),
        if (info != null) ...[
          const SizedBox(height: 18),
          Text('新链接有效期', style: TextStyle(color: context.orbit.textSecondary)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final n in [1, 7, 30, 90])
                OrbitButton(
                  label: '$n 天',
                  compact: true,
                  style: n == days
                      ? OrbitButtonStyle.primary
                      : OrbitButtonStyle.secondary,
                  onPressed: busy ? null : () => setState(() => days = n),
                ),
            ],
          ),
          const SizedBox(height: 16),
          TextField(
            enabled: !busy,
            keyboardType: TextInputType.number,
            onChanged: (v) => limit = v,
            decoration: const InputDecoration(
              labelText: '访问次数上限（留空不限）',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          OrbitButton(
            label: active ? '替换现有链接' : '生成订阅链接',
            style: OrbitButtonStyle.primary,
            onPressed: busy ? null : () => run('create'),
          ),
        ],
        if (busy) const LinearProgressIndicator(),
        if (message != null)
          OrbitBanner(message: message!, tone: OrbitBannerTone.notice),
      ],
    );
  }
}
