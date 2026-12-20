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
        setState(() => message = '请输入原密码；新密码至少 9 位，且不超过 72 字节（中文约 24 个字）');
        return;
      }
      if (next != _repeat.text) {
        setState(() => message = '两次输入的新密码不一致');
        return;
      }
    } else if (_first.text.trim().runes.length > 64) {
      setState(() => message = '昵称最多 64 个字');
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

  Widget field(
    String label,
    TextEditingController controller, {
    required IconData icon,
    bool submit = false,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: OrbitTextField(
      label: label,
      controller: controller,
      prefixIcon: icon,
      enabled: !busy,
      obscureText: widget.password,
      showPasswordToggle: widget.password,
      textInputAction: submit ? TextInputAction.done : TextInputAction.next,
      onSubmitted: submit ? (_) => save() : null,
    ),
  );

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (widget.password) ...[
        const OrbitBanner(
          tone: OrbitBannerTone.warning,
          message: '修改密码后，所有设备都需要用新密码重新登录。当前电脑会先断开代理，清理本地缓存并返回登录界面。',
        ),
        const SizedBox(height: 14),
        field('原密码', _first, icon: LucideIcons.lock),
        field('新密码', _next, icon: LucideIcons.keyRound),
        field('确认新密码', _repeat, icon: LucideIcons.lockKeyhole, submit: true),
      ] else
        field(
          '昵称（最多 64 个字）',
          _first,
          icon: LucideIcons.userRound,
          submit: true,
        ),
      if (message != null) ...[
        OrbitBanner(message: message!, tone: OrbitBannerTone.error),
        const SizedBox(height: 12),
      ],
      const SizedBox(height: 4),
      OrbitButton(
        label: busy
            ? '正在保存…'
            : widget.password
            ? '确认改密并退出登录'
            : '保存昵称',
        icon: widget.password ? LucideIcons.keyRound : LucideIcons.check,
        style: OrbitButtonStyle.primary,
        expand: true,
        loading: busy,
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
  String _comparison(Map current, BigInt previous) {
    final delta =
        Usage.fromJson(Map<String, dynamic>.from(current)).total - previous;
    if (delta == BigInt.zero) return '与上一时段持平';
    final percent = previous == BigInt.zero
        ? ''
        : '（${(delta.abs() * BigInt.from(100) / previous).toStringAsFixed(1)}%）';
    return '本期${delta.isNegative ? '减少' : '增加'} ${PortalOverview.bytes(delta.abs())}$percent';
  }

  Widget summary(String title, Map values, {bool showTopBorder = true}) {
    final usage = Usage.fromJson(Map<String, dynamic>.from(values));
    final conns = values['conns'];
    return OrbitRowLine(
      showTopBorder: showTopBorder,
      title: '$title · ${PortalOverview.bytes(usage.total)}',
      subtitle:
          '上传 ${PortalOverview.bytes(usage.up)}  /  下载 ${PortalOverview.bytes(usage.down)}${conns == null ? '' : '  /  $conns 次连接'}',
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: OrbitSegmentedControl<int>(
            value: days,
            onChanged: (n) => setState(() {
              days = n;
              future = widget.controller.statistics(days);
            }),
            options: const [
              OrbitSegmentOption(value: 7, label: '近 7 天'),
              OrbitSegmentOption(value: 30, label: '近 30 天'),
            ],
          ),
        ),
        const SizedBox(height: 14),
        FutureBuilder<Map<String, dynamic>>(
          future: future,
          builder: (context, s) {
            if (s.connectionState != ConnectionState.done) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: LinearProgressIndicator(),
              );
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
                summary('当前时段', data['current'] as Map, showTopBorder: false),
                if (data['previous'] case {'total': final String total})
                  OrbitRowLine(
                    title:
                        '上一时段 · ${PortalOverview.bytes(BigInt.parse(total))}',
                    subtitle: _comparison(
                      data['current'] as Map,
                      BigInt.parse(total),
                    ),
                  )
                else if (data['previous'] is Map)
                  summary('上一时段', data['previous'] as Map),
                if (data['delayed'] == true) ...[
                  const SizedBox(height: 8),
                  Text(
                    '部分节点上报延迟，当前统计可能偏低',
                    style: TextStyle(fontSize: 12, color: t.warning),
                  ),
                ],
                if (data['partial'] == true) ...[
                  const SizedBox(height: 8),
                  Text(
                    '服务器仅保留了部分时段的数据',
                    style: TextStyle(fontSize: 12, color: t.warning),
                  ),
                ],
                const SizedBox(height: 8),
                Text(
                  data['source'] == 'traffic'
                      ? '当前显示最近流量汇总数据。'
                      : '数据来自服务器统计，包含今天已记录的流量。',
                  style: TextStyle(fontSize: 12, color: t.textMuted),
                ),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _Subscription extends StatefulWidget {
  const _Subscription(this.controller, {this.overview});
  final PortalController controller;
  final PortalOverview? overview;
  @override
  State<_Subscription> createState() => _SubscriptionState();
}

class _SubscriptionState extends State<_Subscription> {
  Map<String, dynamic>? info;
  String? message;
  bool busy = false;
  int days = 30;
  late String _routing = widget.overview?.selectedRouting ?? '';
  final _limitCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    run('status');
  }

  @override
  void dispose() {
    _limitCtrl.dispose();
    super.dispose();
  }

  Future<void> run(String op) async {
    if (busy) return;
    final rawLimit = _limitCtrl.text.trim();
    final times = int.tryParse(rawLimit);
    if (op == 'create' &&
        rawLimit.isNotEmpty &&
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
            ? '旧链接将失效。本机使用该旧链接的订阅会换成新地址，其他设备请手动更新。请勿分享订阅链接。'
            : '撤销后该订阅链接将立即失效（其他设备上已经导入的配置不受影响）。',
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
        routing: _routing.isEmpty ? null : _routing,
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
        if ((result['updated_subscriptions'] as int? ?? 0) > 0) {
          message = '本机订阅地址已替换，请在配置页更新节点。';
        }
      }
    } catch (e) {
      message = e is ClientError ? e.userMessage : '操作未完成，请刷新后重试';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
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
              : '可生成专属链接，方便在其他设备上导入节点配置',
          trailing: OrbitButton(
            label: '刷新',
            icon: LucideIcons.refreshCw,
            compact: true,
            onPressed: busy ? null : () => run('status'),
          ),
        ),
        if (active && expires != null) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(
              '到期 ${PortalOverview.dateText(DateTime.fromMillisecondsSinceEpoch(expires * 1000))}',
              style: TextStyle(fontSize: 12, color: t.textSecondary),
            ),
          ),
        ],
        if (active) ...[
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              OrbitButton(
                label: '复制链接',
                icon: LucideIcons.copy,
                compact: true,
                onPressed: busy ? null : () => run('copy'),
              ),
              OrbitButton(
                label: '撤销链接',
                icon: LucideIcons.trash2,
                style: OrbitButtonStyle.danger,
                compact: true,
                onPressed: busy ? null : () => run('revoke'),
              ),
            ],
          ),
        ],
        if (info != null) ...[
          const SizedBox(height: 16),
          Divider(height: 1, color: t.border),
          const SizedBox(height: 14),
          if (widget.overview?.supportsRouting == true) ...[
            Text(
              '分流方式',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: t.textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final item in [
                  (
                    '',
                    '默认分流（${PortalOverview.routingLabel(widget.overview!.serverRouting ?? 'global')}）',
                    true,
                  ),
                  ('cn', '智能分流', widget.overview!.rulesReady),
                  ('global', '全局代理', true),
                  ('direct', '全局直连', true),
                ])
                  OrbitButton(
                    label: item.$2,
                    compact: true,
                    style: _routing == item.$1
                        ? OrbitButtonStyle.tinted
                        : OrbitButtonStyle.secondary,
                    onPressed: busy || !item.$3
                        ? null
                        : () => setState(() => _routing = item.$1),
                  ),
              ],
            ),
            const SizedBox(height: 14),
          ],
          Text(
            '新链接有效期',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: t.textSecondary,
            ),
          ),
          const SizedBox(height: 8),
          OrbitSegmentedControl<int>(
            expand: true,
            enabled: !busy,
            value: days,
            onChanged: (n) => setState(() => days = n),
            options: const [
              OrbitSegmentOption(value: 1, label: '1 天'),
              OrbitSegmentOption(value: 7, label: '7 天'),
              OrbitSegmentOption(value: 30, label: '30 天'),
              OrbitSegmentOption(value: 90, label: '90 天'),
            ],
          ),
          const SizedBox(height: 14),
          OrbitTextField(
            label: '访问次数上限（留空不限）',
            controller: _limitCtrl,
            prefixIcon: LucideIcons.hash,
            hintText: '1 – 100000',
            enabled: !busy,
            keyboardType: TextInputType.number,
          ),
          const SizedBox(height: 14),
          OrbitButton(
            label: active ? '替换现有链接' : '生成订阅链接',
            icon: LucideIcons.link,
            style: OrbitButtonStyle.primary,
            expand: true,
            onPressed: busy ? null : () => run('create'),
          ),
        ],
        if (busy) ...[
          const SizedBox(height: 12),
          const LinearProgressIndicator(),
        ],
        if (message != null) ...[
          const SizedBox(height: 12),
          OrbitBanner(message: message!, tone: OrbitBannerTone.notice),
        ],
      ],
    );
  }
}
