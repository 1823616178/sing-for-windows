import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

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
    this.profile,
    this.compactHeader = false,
  });

  final ClientController controller;
  final ProfileSummary? profile;
  final ValueChanged<ImportPreview>? onPreviewReady;
  final bool compactHeader;

  @override
  State<PortalLoginForm> createState() => _PortalLoginFormState();
}

class _PortalLoginFormState extends State<PortalLoginForm> {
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
  bool _probing = false;

  String get _baseUrl {
    final host = widget.profile?.sourceHost?.trim();
    if (host != null && host.isNotEmpty) {
      final scheme = widget.profile!.sourceIsHttp ? 'http' : 'https';
      return '$scheme://$host';
    }
    return defaultPortalBaseUrl;
  }

  @override
  void dispose() {
    _name.dispose();
    _scope.dispose();
    _password.dispose();
    _confirm.dispose();
    _display.dispose();
    _invite.dispose();
    super.dispose();
  }

  void _switchMode(bool register) {
    if (_busy || _register == register) return;
    _password.clear();
    _confirm.clear();
    _invite.clear();
    setState(() {
      _notice = null;
      _error = null;
      _register = register;
    });
  }

  Future<void> _probeServer() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _probing = true;
      _notice = null;
      _error = null;
    });
    try {
      final s = await widget.controller.portalHealth(_baseUrl);
      if (mounted) setState(() => _notice = s);
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is ClientError ? e.userMessage : '暂时无法连接服务器，请检查网络是否正常',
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
    if (_busy) return;
    final baseUrl = _baseUrl;
    final userName = _name.text.trim();
    if (userName.isEmpty || _password.text.isEmpty) {
      setState(() => _error = '请输入用户名和密码');
      return;
    }
    if (!_register &&
        _singleServer &&
        !RegExp(r'^[a-z0-9_-]{1,32}$').hasMatch(_scope.text.trim())) {
      setState(() => _error = '地区编号只能包含 1–32 位小写字母、数字、下划线或短横线');
      return;
    }
    if (_register) {
      if (_display.text.trim().runes.length > 64) {
        setState(() => _error = '昵称最多 64 个字');
        return;
      }
      if (!RegExp(r'^[a-z0-9][a-z0-9_-]{0,31}$').hasMatch(userName)) {
        setState(() => _error = '用户名需以小写字母或数字开头，可含下划线或短横线，最多 32 位');
        return;
      }
      if (_password.text.runes.length < 9 ||
          utf8.encode(_password.text).length > 72) {
        setState(() => _error = '密码至少 9 位，且不能超过 72 字节（中文约 24 个字）');
        return;
      }
      if (_password.text != _confirm.text) {
        setState(() => _error = '两次输入的密码不一致，请重新确认');
        return;
      }
    }
    setState(() {
      _notice = null;
      _busy = true;
      _error = null;
    });
    try {
      if (_register) {
        final pending = await widget.controller.portalRegister(
          baseUrl: baseUrl,
          userName: userName,
          password: _password.text,
          displayName: _display.text.trim(),
          invite: _invite.text.trim(),
        );
        if (!mounted) return;
        _password.clear();
        _invite.clear();
        _confirm.clear();
        setState(() {
          _notice = pending
              ? '注册申请已提交，请等待管理员审核通过并分配节点后再登录。'
              : '注册成功！待管理员分配节点后，即可直接登录使用。';
          _busy = false;
          _register = false;
        });
        return;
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
      if (!mounted) {
        await controller.discardPortalLogin(result.previewId);
        return;
      }
      _password.clear();
      if (widget.onPreviewReady != null) {
        setState(() => _busy = false);
        widget.onPreviewReady!(result);
      } else if (ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop(result);
      } else {
        setState(() => _busy = false);
        await controller.discardPortalLogin(result.previewId);
      }
    } catch (e) {
      if (!mounted) return;
      _password.clear();
      _confirm.clear();
      setState(() {
        _busy = false;
        _error = e is ClientError ? e.userMessage : '登录或获取配置失败，请稍后重试';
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
    final t = context.orbit;
    final refresh = widget.profile != null;
    final canSwitchMode = !refresh;
    final activeRouting = _routing ?? (refresh ? null : '');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (canSwitchMode) ...[
          OrbitSegmentedControl<bool>(
            expand: true,
            enabled: !_busy,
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
                ? '注册新账号。若管理员开启了邀请制，请填写邀请码。'
                : refresh
                ? '登录状态已过期，请使用原账号重新登录，确认后即可更新节点配置。'
                : '登录后会自动同步账号流量与最新节点；登录状态在本机加密保存，不会保存明文密码。',
            style: TextStyle(fontSize: 12, height: 1.5, color: t.textSecondary),
          ),
          const SizedBox(height: 14),
        ],
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: OrbitTextField(
            label: '用户名',
            labelTrailing: OrbitInkWell(
              onTap: _busy ? null : _probeServer,
              mouseCursor: _busy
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
              label: '邀请码（按需填写）',
              controller: _invite,
              hintText: '管理员开启邀请注册时填写',
              prefixIcon: LucideIcons.ticket,
              enabled: !_busy,
              textInputAction: TextInputAction.next,
            ),
          ),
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
              : (_busy && !_probing ? '正在登录…' : '登录并获取配置'),
          loading: _busy && !_probing,
          onPressed: _busy ? null : _submit,
        ),
      ],
    );
  }
}
