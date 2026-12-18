part of 'portal_account.dart';

class _Activity extends StatefulWidget {
  const _Activity(this.controller);
  final PortalController controller;
  @override
  State<_Activity> createState() => _ActivityState();
}

class _ActivityState extends State<_Activity> {
  static const labels = {
    'user_register': '注册账号',
    'user_login': '登录',
    'user_revoke': '设备下线',
    'user_download': '同步配置',
    'user_group': '分组变更',
    'provision_login': '登录设置变更',
    'provision_rotate': '重置节点密钥',
    'provision_status': '账号状态变更',
    'provision_quota': '调整额度',
    'quota_add': '追加流量',
    'provision_metadata': '更新资料',
    'provision_assignments': '调整节点',
    'provision_disconnect': '断开连接',
    'registration': '注册状态更新',
  };
  PortalActivity? data;
  String? error;
  StreamSubscription<PortalActivity>? subscription;
  Timer? retry;
  int generation = 0;
  bool refreshing = false;

  @override
  void initState() {
    super.initState();
    connect();
  }

  void connect() {
    if (refreshing) return;
    setState(() => refreshing = true);
    retry?.cancel();
    subscription?.cancel();
    final attempt = ++generation;
    bool current() => mounted && attempt == generation;
    var received = false;
    subscription = widget.controller.activity().listen(
      (snapshot) {
        if (!current()) return;
        received = true;
        setState(() {
          refreshing = false;
          data = snapshot;
          error = null;
        });
      },
      onError: (Object e) {
        if (!current()) return;
        setState(() {
          refreshing = false;
          error = _message(e);
        });
        if (e is ClientError && e.retryable) {
          retry = Timer(const Duration(seconds: 30), connect);
        }
      },
      cancelOnError: true,
      onDone: () {
        if (!current()) return;
        if (!received) {
          setState(() {
            refreshing = false;
            error = '账号记录连接中断，稍后自动重试';
          });
        }
        retry = Timer(
          Duration(seconds: received && data!.live ? 3 : 30),
          connect,
        );
      },
    );
  }

  @override
  void dispose() {
    generation++;
    retry?.cancel();
    subscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = data;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                snapshot == null
                    ? '最近 30 条操作'
                    : snapshot.live
                    ? '最近 30 条操作 · 实时更新'
                    : '最近 30 条操作 · 每 30 秒刷新',
                style: TextStyle(
                  fontSize: 12,
                  color: context.orbit.textSecondary,
                ),
              ),
            ),
            OrbitButton(
              label: '刷新',
              icon: LucideIcons.refreshCw,
              compact: true,
              loading: refreshing,
              onPressed: snapshot?.live == true && error == null
                  ? null
                  : connect,
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (error != null)
          OrbitBanner(message: error!, tone: OrbitBannerTone.warning)
        else if (snapshot == null)
          const LinearProgressIndicator(),
        if (snapshot != null && snapshot.items.isEmpty)
          const OrbitBanner(message: '暂无操作记录', tone: OrbitBannerTone.notice),
        if (snapshot != null)
          for (final (i, item) in snapshot.items.indexed)
            OrbitRowLine(
              showTopBorder: i > 0,
              title: labels[item.action] ?? item.action,
              subtitle: PortalOverview.dateText(item.time),
            ),
      ],
    );
  }
}

class _Rotate extends StatefulWidget {
  const _Rotate(this.controller);
  final PortalController controller;
  @override
  State<_Rotate> createState() => _RotateState();
}

class _RotateState extends State<_Rotate> {
  final password = TextEditingController();
  bool busy = false;
  bool done = false;
  String? error;

  @override
  void dispose() {
    password.dispose();
    super.dispose();
  }

  Future<void> submit() async {
    if (busy || done) return;
    if (password.text.isEmpty) {
      setState(() => error = '请输入当前登录密码');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    final ok = await _confirm(
      context,
      '确认重置全部节点密钥？',
      '重置后所有节点会更换新密钥，旧配置和旧订阅链接都会失效，需要重新同步配置才能连接。账号登录密码保持不变。',
      '确认重置',
    );
    if (!mounted) return;
    if (!ok) {
      password.clear();
      setState(() => busy = false);
      return;
    }
    try {
      final request = widget.controller.rotate(password.text);
      password.clear();
      await request;
      if (mounted) setState(() => done = true);
    } catch (e) {
      if (mounted) setState(() => error = _message(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (done) {
      return const OrbitBanner(
        message: '已提交密钥重置，正在等待节点更新生效。生效后请点击「同步」更新配置并重新连接；使用订阅链接的设备请重新生成链接。',
        tone: OrbitBannerTone.notice,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const OrbitBanner(
          message: '如果怀疑配置泄露，可在此一键重置所有节点密钥。旧配置和订阅链接会失效，当前连接可能短暂中断；登录密码不会改变。',
          tone: OrbitBannerTone.warning,
        ),
        const SizedBox(height: 14),
        OrbitTextField(
          label: '当前登录密码',
          controller: password,
          enabled: !busy,
          obscureText: true,
          showPasswordToggle: true,
          prefixIcon: LucideIcons.lock,
          textInputAction: TextInputAction.done,
        ),
        if (error != null) ...[
          const SizedBox(height: 12),
          OrbitBanner(message: error!, tone: OrbitBannerTone.error),
        ],
        const SizedBox(height: 14),
        OrbitButton(
          label: busy ? '正在确认…' : '重置全部节点密钥',
          style: OrbitButtonStyle.danger,
          expand: true,
          onPressed: busy ? null : submit,
        ),
      ],
    );
  }
}
