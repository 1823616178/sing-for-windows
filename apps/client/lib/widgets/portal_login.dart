import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import 'cap_cat.dart';
import 'orbit_ui.dart';

const _nodeProvisioningNotice =
    '别急，正在下发节点，大概30秒，页面并没有卡死，你看他们三个还在踢球不是吗？';

Future<ImportPreview?> showPortalLogin(
  BuildContext context,
  ClientController controller, {
  ProfileSummary? profile,
}) => showOrbitModal<ImportPreview>(
  context: context,
  title: profile == null ? '账号登录' : '重新登录账号',
  icon: LucideIcons.userRound,
  barrierDismissible: false,
  body: PortalLoginForm(controller: controller, profile: profile),
  actions: const [],
);

class PortalLoginForm extends StatefulWidget {
  const PortalLoginForm({
    super.key,
    required this.controller,
    this.onPreviewReady,
    this.onProvisioningChanged,
    this.profile,
    this.compactHeader = false,
  });

  final ClientController controller;
  final ProfileSummary? profile;
  final FutureOr<String?> Function(ImportPreview)? onPreviewReady;
  final ValueChanged<bool>? onProvisioningChanged;
  final bool compactHeader;

  @override
  State<PortalLoginForm> createState() => _PortalLoginFormState();
}

class _PortalLoginFormState extends State<PortalLoginForm>
    with WidgetsBindingObserver {
  LoginWaiting? _waiting;
  Timer? _poll;
  bool _visible = true;
  bool _notifiedProvisioning = false;

  void _syncProvisioning(bool active) {
    if (_notifiedProvisioning == active) return;
    _notifiedProvisioning = active;
    widget.onProvisioningChanged?.call(active);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null) didChangeAppLifecycleState(state);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _visible =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    _schedulePoll();
  }

  void _schedulePoll() {
    _poll?.cancel();
    final waiting = _waiting;
    if (!_visible || waiting == null || _busy) return;
    _poll = Timer(
      Duration(seconds: waiting.reason == 'node_pending' ? 3 : 15),
      () {
        if (ModalRoute.isCurrentOf(context) == false) {
          _schedulePoll();
        } else {
          unawaited(_resume());
        }
      },
    );
  }

  Future<void> _resume([String? server]) async {
    final waiting = _waiting;
    if (_busy || waiting == null) return;
    final ctrl = widget.controller;
    _poll?.cancel();
    setState(() => _busy = true);
    try {
      final step = await ctrl.resumePortalLogin(waiting.candidateId, server);
      if (!mounted || _waiting != waiting) {
        await ctrl.discardPortalLogin(step.candidateId);
        return;
      }
      await _acceptStep(ctrl, step);
    } catch (e) {
      if (!mounted || _waiting != waiting) return;
      _cancelWait();
      setState(
        () => _error = e is ClientError ? e.userMessage : '刷新节点失败，请重新登录',
      );
    }
  }

  void _cancelWait() {
    _poll?.cancel();
    final waiting = _waiting;
    setState(() {
      _waiting = null;
      _notice = null;
      _busy = false;
    });
    _syncProvisioning(false);
    if (waiting != null) {
      unawaited(widget.controller.discardPortalLogin(waiting.candidateId));
    }
  }

  Future<void> _acceptStep(
    ClientController controller,
    PortalLoginStep step,
  ) async {
    if (!mounted) {
      await controller.discardPortalLogin(step.candidateId);
      return;
    }
    _password.clear();
    _poll?.cancel();
    if (step is LoginWaiting) {
      setState(() {
        _waiting = step;
        _busy = false;
      });
      _syncProvisioning(step.reason == 'node_pending');
      _schedulePoll();
      return;
    }
    final preview = step as ImportPreview;
    _waiting = null;
    _syncProvisioning(false);
    if (widget.onPreviewReady != null) {
      setState(() {
        _busy = true;
        _importing = true;
        _error = null;
      });
      try {
        final err = await widget.onPreviewReady!(preview);
        if (!mounted) return;
        setState(() {
          _busy = false;
          _importing = false;
          if (err != null && err.isNotEmpty) _error = err;
        });
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _busy = false;
          _importing = false;
          _error = e is ClientError ? e.userMessage : e.toString();
        });
      }
    } else if (ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop(preview);
    } else {
      setState(() => _busy = false);
      await controller.discardPortalLogin(preview.previewId);
    }
  }

  Widget _progress(LoginWaiting waiting) {
    final pending = waiting.reason == 'node_pending';
    final label = switch (waiting.reason) {
      'node_stale' => '节点状态同步超时',
      'node_failed' => '节点配置异常',
      'rollback_failed' => '节点配置回滚失败',
      _ => '正在下发节点配置',
    };
    return Column(
      key: ValueKey(waiting.candidateId),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(label, style: OrbitFonts.heading(context, size: 16)),
            ),
            if (pending) const OrbitTag(label: '预计 ~30s', muted: true),
          ],
        ),
        if (pending) ...[
          const SizedBox(height: 10),
          const OrbitBanner(
            tone: OrbitBannerTone.notice,
            message: _nodeProvisioningNotice,
          ),
          if (!widget.compactHeader) ...[
            const SizedBox(height: 6),
            const Center(child: PetLineup(size: 84, starting: true)),
          ],
          const SizedBox(height: 12),
          const ProvisioningMarquee(),
          const SizedBox(height: 8),
        ] else
          const SizedBox(height: 12),
        LinearProgressIndicator(
          value: waiting.enabled == 0 ? 0 : waiting.applied / waiting.enabled,
          color: pending ? context.orbit.accentPrimary : context.orbit.error,
          backgroundColor: context.orbit.borderControl,
        ),
        const SizedBox(height: 8),
        Text(
          '已生效 ${waiting.applied} / ${waiting.enabled} · ${pending ? "每 3 秒刷新，全部就绪后自动导入" : "请联系管理员检查，每 15 秒刷新"}',
          style: TextStyle(fontSize: 12, color: context.orbit.textSecondary),
        ),
        if (waiting.servers.isNotEmpty) ...[
          const SizedBox(height: 14),
          const Text('也可先导入已生效的单个地区'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final entry in waiting.servers.entries)
                OrbitButton(
                  label: '${entry.value} · ${entry.key}',
                  compact: true,
                  onPressed: _busy ? null : () => _resume(entry.key),
                ),
            ],
          ),
        ],
        const SizedBox(height: 14),
        OrbitButton(label: '取消本次登录', onPressed: _cancelWait),
      ],
    );
  }

  final _name = TextEditingController();
  final _scope = TextEditingController();
  bool _singleServer = false;
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  final _display = TextEditingController();
  final _invite = TextEditingController();
  bool _register = false;
  String? _routing;
  String? _notice;
  String? _error;
  bool _busy = false;
  bool _importing = false;
  bool _probing = false;
  bool _fetchingInvite = false;
  String? _inviteError;
  bool _savingGateway = false;

  bool get _locked => _busy || _fetchingInvite || _savingGateway;

  String get _baseUrl {
    final host = widget.profile?.sourceHost?.trim();
    if (host != null && host.isNotEmpty) {
      final scheme = widget.profile!.sourceIsHttp ? 'http' : 'https';
      return '$scheme://$host';
    }
    return widget.controller.currentSnapshot.preferences.portalBaseUrl;
  }

  Future<void> _switchGateway() async {
    if (_locked || widget.profile != null) return;
    final next = await showOrbitModal<String>(
      context: context,
      title: '切换网关',
      icon: LucideIcons.server,
      body: _GatewayEditor(initialUrl: _baseUrl),
      actions: const [],
    );
    if (!mounted || next == null || next == _baseUrl) return;
    setState(() {
      _savingGateway = true;
      _notice = null;
      _error = null;
    });
    final saved = await widget.controller.setPortalBaseUrl(next);
    if (!mounted) return;
    if (saved) {
      _password.clear();
      _confirm.clear();
      _invite.clear();
      _scope.clear();
    }
    setState(() {
      _savingGateway = false;
      if (saved) {
        _inviteError = null;
        _singleServer = false;
      } else {
        _error = '网关地址未保存，请检查地址后重试';
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    if (_waiting case final waiting?) {
      unawaited(widget.controller.discardPortalLogin(waiting.candidateId));
    }
    _name.dispose();
    _scope.dispose();
    _password.dispose();
    _confirm.dispose();
    _display.dispose();
    _invite.dispose();
    super.dispose();
  }

  void _switchMode(bool register) {
    if (_locked || _register == register) return;
    _password.clear();
    _confirm.clear();
    _invite.clear();
    setState(() {
      _notice = null;
      _error = null;
      _inviteError = null;
      _register = register;
    });
  }

  Future<void> _fetchInvite() async {
    if (!_register || _locked) return;
    setState(() {
      _fetchingInvite = true;
      _inviteError = null;
      _notice = null;
      _error = null;
    });
    try {
      final code = await widget.controller.portalInvitation(_baseUrl);
      if (mounted) {
        _invite.text = code;
        setState(() => _notice = '已填入一次性邀请码。领取后不会预留，请尽快完成注册。');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _inviteError = e is ClientError ? e.userMessage : '获取邀请码失败，请稍后重试';
      });
    } finally {
      if (mounted) setState(() => _fetchingInvite = false);
    }
  }

  Future<void> _probeServer() async {
    if (_locked) return;
    setState(() {
      _busy = true;
      _probing = true;
      _notice = null;
      _error = null;
      _inviteError = null;
    });
    try {
      final s = await widget.controller.portalHealth(_baseUrl);
      if (mounted) setState(() => _notice = s);
    } catch (e) {
      if (mounted) {
        setState(
          () =>
              _error = e is ClientError ? e.userMessage : '暂时无法连接服务器，请检查网络是否正常',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _probing = false;
        });
      }
    }
  }

  Future<void> _submit() async {
    if (_locked) return;
    final baseUrl = _baseUrl;
    final userName = _name.text.trim();
    final invite = _invite.text.trim();
    void failForm(String message) {
      setState(() {
        _notice = null;
        _inviteError = null;
        _error = message;
      });
    }

    if (_register && (invite.isEmpty || invite.runes.length > 128)) {
      setState(() {
        _notice = null;
        _error = null;
        _inviteError = invite.isEmpty ? '请输入或随机获取邀请码' : '邀请码最多 128 个字符';
      });
      return;
    }
    if (userName.isEmpty || _password.text.isEmpty) {
      failForm('请输入用户名和密码');
      return;
    }
    if (!_register &&
        _singleServer &&
        !RegExp(r'^[a-z0-9_-]{1,32}$').hasMatch(_scope.text.trim())) {
      failForm('地区编号只能包含 1–32 位小写字母、数字、下划线或短横线');
      return;
    }
    if (_register) {
      if (_display.text.trim().runes.length > 64) {
        failForm('昵称最多 64 个字');
        return;
      }
      if (!RegExp(r'^[a-z0-9][a-z0-9_-]{0,31}$').hasMatch(userName)) {
        failForm('用户名需以小写字母或数字开头，可含下划线或短横线，最多 32 位');
        return;
      }
      if (_password.text.runes.length < 9 ||
          utf8.encode(_password.text).length > 72) {
        failForm('密码至少 9 位，且不能超过 72 字节（中文约 24 个字）');
        return;
      }
      if (_password.text != _confirm.text) {
        failForm('两次输入的密码不一致，请重新确认');
        return;
      }
    }
    setState(() {
      _notice = null;
      _busy = true;
      _error = null;
      _inviteError = null;
    });
    try {
      if (_register) {
        final pending = await widget.controller.portalRegister(
          baseUrl: baseUrl,
          userName: userName,
          password: _password.text,
          displayName: _display.text.trim(),
          invite: invite,
        );
        if (!mounted) return;
        _invite.clear();
        _confirm.clear();
        setState(() {
          _notice = pending ? '注册申请已提交，请等待管理员审核通过后再登录。' : '注册成功，正在登录并获取节点。';
          _busy = !pending;
          _register = false;
        });
        if (pending) {
          _password.clear();
          return;
        }
      }
      final controller = widget.controller;
      final result = await controller.previewPortalLogin(
        baseUrl: baseUrl,
        userName: userName,
        password: _password.text,
        profileId: widget.profile?.id,
        server: _singleServer ? _scope.text.trim() : null,
        routing: _routing,
      );
      await _acceptStep(controller, result);
    } catch (e) {
      if (!mounted) return;
      if (_register && e is ClientError && e.fieldPath == 'invite') {
        _invite.clear();
        setState(() {
          _busy = false;
          _inviteError = e.userMessage;
        });
        return;
      }
      _password.clear();
      _confirm.clear();
      setState(() {
        _busy = false;
        if (_notice != null) _notice = '账号已创建，请重新登录，无需再次注册。';
        _error = e is ClientError
            ? e.userMessage
            : _register
            ? '注册失败，请稍后重试'
            : '登录或获取配置失败，请稍后重试';
      });
    }
  }

  String _routingHint(String? active, bool refresh) => switch (active) {
    null when refresh => '保持当前配置的分流方式不变',
    '' || null => '按管理员为账号设置的默认规则分流',
    'cn' => '国内网站直连，海外网站自动走代理',
    'global' => '除局域网外，全部网络流量都走代理',
    'direct' => '全部直接连接，不经过代理节点',
    _ => '',
  };

  @override
  Widget build(BuildContext context) {
    if (_waiting case final waiting?) return _progress(waiting);
    final t = context.orbit;
    final refresh = widget.profile != null;
    final canSwitchMode = !refresh;
    final activeRouting = _routing ?? (refresh ? null : '');
    final registrationHint = _baseUrl == defaultPortalBaseUrl
        ? '使用有效邀请码注册，无需审核，注册成功后即可登录。邀请码仅限使用一次。'
        : '注册需要一次性邀请码。请手动输入或点击「随机获取邀请码」。';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (canSwitchMode) ...[
          OrbitSegmentedControl<bool>(
            expand: true,
            enabled: !_locked,
            value: _register,
            onChanged: _switchMode,
            options: const [
              OrbitSegmentOption(
                value: false,
                label: '登录账号',
                icon: LucideIcons.logIn,
              ),
              OrbitSegmentOption(
                value: true,
                label: '注册账号',
                icon: LucideIcons.userPlus,
              ),
            ],
          ),
          const SizedBox(height: 12),
        ],
        if (!widget.compactHeader || _register || refresh) ...[
          Text(
            _register
                ? registrationHint
                : refresh
                ? '登录状态已过期，请使用原账号重新登录，确认后即可更新节点配置。'
                : '登录后会自动同步账号流量与最新节点；登录状态在本机加密保存，不会保存明文密码。',
            style: TextStyle(fontSize: 12, height: 1.5, color: t.textSecondary),
          ),
          const SizedBox(height: 14),
        ],
        Row(
          children: [
            Icon(LucideIcons.server, size: 14, color: t.textMuted),
            const SizedBox(width: 6),
            Expanded(
              child: Tooltip(
                message: _baseUrl,
                child: Text(
                  _baseUrl,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: t.textSecondary),
                ),
              ),
            ),
            if (!refresh)
              OrbitButton(
                compact: true,
                label: _savingGateway ? '保存中…' : '切换网关',
                icon: LucideIcons.arrowRightLeft,
                style: OrbitButtonStyle.link,
                onPressed: _locked ? null : _switchGateway,
              ),
          ],
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: OrbitTextField(
            label: '用户名',
            labelTrailing: OrbitInkWell(
              onTap: _locked ? null : _probeServer,
              mouseCursor: _locked
                  ? SystemMouseCursors.basic
                  : SystemMouseCursors.click,
              borderRadius: BorderRadius.circular(4),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _probing ? LucideIcons.loader : LucideIcons.radio,
                      size: 12,
                      color: _busy ? t.textDisabled : t.accentPrimary,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      _probing ? '检测中…' : '检测服务器状态',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: _busy ? t.textDisabled : t.accentPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            controller: _name,
            hintText: _register ? '小写字母或数字开头，1–32 位' : '请输入用户名',
            prefixIcon: LucideIcons.userRound,
            enabled: !_busy,
            autofocus: !widget.compactHeader || refresh,
            textInputAction: TextInputAction.next,
          ),
        ),
        if (_register) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: OrbitTextField(
              label: '昵称（可选）',
              controller: _display,
              hintText: '用于界面显示，可留空',
              prefixIcon: LucideIcons.badgeInfo,
              enabled: !_busy,
              textInputAction: TextInputAction.next,
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: OrbitTextField(
              label: '邀请码（必填）',
              labelTrailing: OrbitButton(
                compact: true,
                icon: LucideIcons.shuffle,
                label: _fetchingInvite ? '正在获取…' : '随机获取邀请码',
                style: OrbitButtonStyle.link,
                loading: _fetchingInvite,
                onPressed: _locked ? null : _fetchInvite,
              ),
              controller: _invite,
              hintText: '输入邀请码或点击上方随机获取',
              prefixIcon: LucideIcons.ticket,
              enabled: !_locked,
              onChanged: (_) {
                if (_inviteError != null) setState(() => _inviteError = null);
              },
              textInputAction: TextInputAction.next,
            ),
          ),
          if (_inviteError != null) ...[
            OrbitBanner(tone: OrbitBannerTone.error, message: _inviteError!),
            const SizedBox(height: 12),
          ],
        ],
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: OrbitTextField(
            label: '密码',
            controller: _password,
            hintText: _register ? '至少 9 位，不超过 72 字节' : '请输入密码',
            prefixIcon: LucideIcons.lock,
            obscureText: true,
            showPasswordToggle: true,
            enabled: !_busy,
            textInputAction: _register
                ? TextInputAction.next
                : TextInputAction.done,
            onSubmitted: _register ? null : (_) => _submit(),
          ),
        ),
        if (_register)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: OrbitTextField(
              label: '确认密码',
              controller: _confirm,
              hintText: '请再次输入密码',
              prefixIcon: LucideIcons.lockKeyhole,
              obscureText: true,
              showPasswordToggle: true,
              enabled: !_busy,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
            ),
          ),
        if (!_register) ...[
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '分流方式',
                style: TextStyle(fontSize: 12, color: t.textSecondary),
              ),
              if (canSwitchMode)
                OrbitButton(
                  label: _singleServer ? '使用全部地区' : '仅选单个地区',
                  compact: true,
                  style: OrbitButtonStyle.link,
                  onPressed: _busy
                      ? null
                      : () => setState(() {
                          _singleServer = !_singleServer;
                          _error = null;
                        }),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final mode in <(String?, String)>[
                if (refresh) (null, '沿用原设置'),
                ('', '默认分流'),
                ('cn', '智能分流'),
                ('global', '全局代理'),
                ('direct', '全局直连'),
              ])
                OrbitButton(
                  label: mode.$2,
                  compact: true,
                  style: activeRouting == mode.$1
                      ? OrbitButtonStyle.tinted
                      : OrbitButtonStyle.secondary,
                  onPressed: _busy
                      ? null
                      : () => setState(() => _routing = mode.$1),
                ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            _routingHint(activeRouting, refresh),
            style: TextStyle(fontSize: 11.5, color: t.textMuted),
          ),
          const SizedBox(height: 12),
        ],
        if (!_register && _singleServer) ...[
          OrbitTextField(
            label: '仅导入指定地区',
            controller: _scope,
            hintText: '填写管理员提供的地区编号，例如 hk1',
            enabled: !_busy,
            prefixIcon: LucideIcons.server,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 12),
        ],
        if (_notice != null) ...[
          OrbitBanner(tone: OrbitBannerTone.notice, message: _notice!),
          const SizedBox(height: 12),
        ],
        if (_error != null) ...[
          OrbitBanner(tone: OrbitBannerTone.error, message: _error!),
          const SizedBox(height: 12),
        ],
        const SizedBox(height: 2),
        OrbitButton(
          style: OrbitButtonStyle.primary,
          expand: true,
          icon: _busy && !_probing
              ? LucideIcons.loader
              : (_register ? LucideIcons.userPlus : LucideIcons.logIn),
          label: _register
              ? (_busy && !_probing ? '正在提交注册…' : '提交注册')
              : (_importing
                    ? '正在自动导入配置…'
                    : (_busy && !_probing ? '正在登录…' : '登录并获取配置')),
          loading: _busy && !_probing,
          onPressed: _locked ? null : _submit,
        ),
      ],
    );
  }
}

class _GatewayEditor extends StatefulWidget {
  const _GatewayEditor({required this.initialUrl});

  final String initialUrl;

  @override
  State<_GatewayEditor> createState() => _GatewayEditorState();
}

class _GatewayEditorState extends State<_GatewayEditor> {
  late final _address = TextEditingController(text: widget.initialUrl);
  bool _invalid = false;

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  void _save() {
    final raw = _address.text.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.port < 1 ||
        uri.port > 65535 ||
        !RegExp(r'^[^:]+://[^/@\\?#%\s]+(?<!:)(?:/portal)?/?$').hasMatch(raw)) {
      setState(() => _invalid = true);
      return;
    }
    Navigator.of(context).pop(uri.origin);
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      OrbitTextField(
        controller: _address,
        label: '网关地址',
        labelTrailing: OrbitButton(
          compact: true,
          label: '恢复默认',
          style: OrbitButtonStyle.link,
          onPressed: () {
            _address.text = defaultPortalBaseUrl;
            setState(() => _invalid = false);
          },
        ),
        hintText: 'https://example.com:8443',
        keyboardType: TextInputType.url,
        autofocus: true,
        onChanged: (_) {
          if (_invalid) setState(() => _invalid = false);
        },
        onSubmitted: (_) => _save(),
      ),
      const SizedBox(height: 8),
      if (_invalid)
        const OrbitBanner(
          tone: OrbitBannerTone.error,
          message: '请输入完整的 HTTP 或 HTTPS 地址，例如 https://example.com:8443',
        )
      else
        Text(
          '登录、注册和获取邀请码将使用此网关。请仅填写可信地址，建议使用 HTTPS，HTTP 会明文传输密码。',
          style: TextStyle(
            fontSize: 12,
            height: 1.5,
            color: context.orbit.textSecondary,
          ),
        ),
      const SizedBox(height: 16),
      Wrap(
        alignment: WrapAlignment.end,
        spacing: 8,
        children: [
          OrbitButton(
            label: '取消',
            onPressed: () => Navigator.of(context).pop(),
          ),
          OrbitButton(
            label: '保存',
            style: OrbitButtonStyle.primary,
            onPressed: _save,
          ),
        ],
      ),
    ],
  );
}

/// Local back-and-forth luminous Obsidian Gold marquee rendered above the
/// provisioning progress bar so users can see active local motion even at 0%.
class ProvisioningMarquee extends StatefulWidget {
  const ProvisioningMarquee({super.key});

  @override
  State<ProvisioningMarquee> createState() => _ProvisioningMarqueeState();
}

class _ProvisioningMarqueeState extends State<ProvisioningMarquee>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1250),
  );
  bool _visible = true;
  bool _enabled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _visible = _isVisible(WidgetsBinding.instance.lifecycleState);
  }

  bool _isVisible(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _visible = _isVisible(state);
    _syncTicker();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _enabled =
        !OrbitMotion.reduced(context) &&
        TickerMode.of(context) &&
        ModalRoute.isCurrentOf(context) != false;
    _syncTicker();
  }

  void _syncTicker() {
    final play = _visible && _enabled;
    if (play) {
      if (!_controller.isAnimating) {
        _controller.repeat(reverse: true);
      }
    } else {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    return Semantics(
      label: '正在同步并下发节点',
      child: RepaintBoundary(
        child: Container(
          height: 8,
          decoration: BoxDecoration(
            color: t.appBg,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: t.borderSubtle),
          ),
          clipBehavior: Clip.antiAlias,
          child: CustomPaint(
            painter: _MarqueePainter(
              animation: _controller,
              animated: _enabled,
              gold: t.accentPrimary,
              goldBright: t.accentPrimaryHover,
              jade: t.accentSecondary,
              dotColor: t.borderControl,
            ),
            size: const Size(double.infinity, 8),
          ),
        ),
      ),
    );
  }
}

class _MarqueePainter extends CustomPainter {
  _MarqueePainter({
    required this.animation,
    required this.animated,
    required this.gold,
    required this.goldBright,
    required this.jade,
    required this.dotColor,
  }) : super(repaint: animation);

  final AnimationController animation;
  final bool animated;
  final Color gold;
  final Color goldBright;
  final Color jade;
  final Color dotColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    // Subtle evenly spaced static groove markers so motion reads crisply.
    final dotPaint = Paint()..color = dotColor.withValues(alpha: 0.45);
    const step = 12.0;
    final cy = size.height / 2;
    for (double x = 8; x < size.width - 4; x += step) {
      canvas.drawCircle(Offset(x, cy), 1.0, dotPaint);
    }

    final barWidth = math.min(
      size.width,
      math.max(44.0, math.min(120.0, size.width * 0.30)),
    );
    final travel = math.max(0.0, size.width - barWidth);
    final t = animated ? Curves.easeInOutSine.transform(animation.value) : 0.5;
    final left = travel * t;
    final rect = Rect.fromLTWH(left, 1, barWidth, math.max(1.0, size.height - 2));
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(999));

    final forward = animation.status != AnimationStatus.reverse;
    final colors = forward
        ? [
            gold.withValues(alpha: 0.12),
            gold,
            goldBright,
            jade,
            jade.withValues(alpha: 0.28),
          ]
        : [
            jade.withValues(alpha: 0.28),
            jade,
            goldBright,
            gold,
            gold.withValues(alpha: 0.12),
          ];

    // Soft internal glow halo
    final glowPaint = Paint()
      ..shader = LinearGradient(
        colors: colors,
        stops: const [0.0, 0.32, 0.62, 0.86, 1.0],
      ).createShader(rect)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5);
    canvas.drawRRect(rrect, glowPaint);

    // Crisp luminous core capsule
    final corePaint = Paint()
      ..shader = LinearGradient(
        colors: colors,
        stops: const [0.0, 0.32, 0.62, 0.86, 1.0],
      ).createShader(rect);
    canvas.drawRRect(rrect, corePaint);
  }

  @override
  bool shouldRepaint(_MarqueePainter old) =>
      old.animated != animated ||
      old.gold != gold ||
      old.goldBright != goldBright ||
      old.jade != jade ||
      old.dotColor != dotColor;
}
