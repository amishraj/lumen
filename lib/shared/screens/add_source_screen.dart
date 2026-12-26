import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/models.dart';
import '../../data/sources/realdebrid_service.dart';
import '../../state/credential_vault.dart';
import '../../state/providers.dart';
import '../lumen_theme.dart';
import '../widgets/focusable_item.dart';
import '../widgets/rd_connect_sheet.dart';
import '../widgets/tv_text_field.dart';
import 'setup_accounts_screen.dart';

/// Add an M3U playlist or Xtream Codes account, then run the first sync with
/// live progress. This is the only "heavy" moment — everything after is instant.
class AddSourceScreen extends ConsumerStatefulWidget {
  const AddSourceScreen({super.key, this.firstRun = false});

  /// Opened from onboarding: lead with the "how will you watch?" chooser, so a
  /// Real-Debrid-only setup is possible. This must be said explicitly — it used
  /// to be inferred from there being no route to pop, which stopped being true
  /// once onboarding started pushing this screen, and hid Real-Debrid entirely.
  final bool firstRun;

  @override
  ConsumerState<AddSourceScreen> createState() => _AddSourceScreenState();
}

class _AddSourceScreenState extends ConsumerState<AddSourceScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tab = TabController(length: 2, vsync: this)
    ..addListener(_onTabChanged);

  void _onTabChanged() {
    if (mounted) setState(() {});
  }

  final _nameCtl = TextEditingController();
  final _urlCtl = TextEditingController();
  final _userCtl = TextEditingController();
  final _passCtl = TextEditingController();
  final _portalCtl = TextEditingController();

  String? _status;
  bool _busy = false;

  /// First-run journey: null = show the "how will you watch?" chooser,
  /// false = IPTV only, true = IPTV + Real-Debrid. When this screen is opened
  /// from Settings the chooser is skipped entirely.
  bool? _withDebrid;

  /// Debrid-only setup: no IPTV form at all — connect Real-Debrid and start.
  /// A placeholder source row is created so the rest of the app has an id to
  /// key on; live/IPTV surfaces simply stay empty until a source is added.
  bool _debridOnly = false;
  bool _rdLinked = false;

  /// Also true when it was linked elsewhere (the optional accounts step).
  bool get _rdConnected =>
      _rdLinked || (ref.watch(rdEnabledProvider).valueOrNull ?? false);

  @override
  void dispose() {
    _tab.removeListener(_onTabChanged);
    _tab.dispose();
    _nameCtl.dispose();
    _urlCtl.dispose();
    _userCtl.dispose();
    _passCtl.dispose();
    _portalCtl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final isXtream = _tab.index == 1;
    final repo = await ref.read(repositoryProvider.future);

    final pl = Playlist(
      name: _nameCtl.text.trim().isEmpty
          ? (isXtream ? 'Xtream account' : 'My playlist')
          : _nameCtl.text.trim(),
      kind: isXtream ? SourceKind.xtream : SourceKind.m3u,
      url: (isXtream ? _portalCtl.text : _urlCtl.text).trim(),
      username: isXtream ? _userCtl.text.trim() : null,
      password: isXtream ? _passCtl.text.trim() : null,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );

    if (pl.url.isEmpty) {
      setState(() => _status =
          'Please enter a ${isXtream ? "portal URL" : "playlist URL"}.');
      return;
    }

    setState(() {
      _busy = true;
      _status = 'Starting…';
    });

    try {
      final saved = await repo.addPlaylist(pl);
      await for (final p in repo.sync(saved)) {
        if (!mounted) return;
        setState(() => _status =
            p.written > 0 ? '${p.stage}  (${p.written} items)' : p.stage);
      }
      // Set the active source first, then refresh the list. When onboarding is
      // the root screen (first run) there's no route to pop — invalidating
      // playlistsProvider rebuilds HomeScreen into the tabbed UI. Only pop when
      // we were actually pushed (e.g. from Settings → Add source).
      ref.read(activePlaylistProvider.notifier).state =
          (await repo.playlists()).firstWhere((e) => e.id == saved.id);
      ref.invalidate(playlistsProvider);
      // Snapshot the new source (+ any tokens) into the reinstall vault.
      unawaited(CredentialVault.instance.save(repo));
      if (!mounted) return;
      if (Navigator.of(context).canPop()) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = 'Failed: $e';
        });
      }
    }
  }

  /// Debrid-only path: persist the placeholder source and enter the app —
  /// there is nothing to download or sync.
  Future<void> _saveDebridOnly() async {
    setState(() {
      _busy = true;
      _status = 'Setting up…';
    });
    try {
      final repo = await ref.read(repositoryProvider.future);
      // A background sync may already have derived the placeholder from the
      // token that was just saved — reuse it rather than adding a second.
      final existing = (await repo.playlists()).where(isDebridSentinel);
      final saved = existing.isNotEmpty
          ? existing.first
          : await repo.addPlaylist(Playlist(
              name: 'Real-Debrid',
              kind: SourceKind.m3u,
              url: kDebridSentinelUrl,
              createdAt: DateTime.now().millisecondsSinceEpoch,
            ));
      ref.read(activePlaylistProvider.notifier).state =
          (await repo.playlists()).firstWhere((e) => e.id == saved.id);
      ref.invalidate(playlistsProvider);
      // Snapshot the setup (+ tokens) into the reinstall vault.
      unawaited(CredentialVault.instance.save(repo));
      if (!mounted) return;
      if (Navigator.of(context).canPop()) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = 'Failed: $e';
        });
      }
    }
  }

  /// Debrid-only pane: a single connect step, then straight into the app.
  Widget _debridOnlyPane() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FocusableItem(
          autofocus: true,
          borderRadius: 14,
          onActivate: () async {
            final ok = await showRdConnectSheet(context, ref);
            if (ok && mounted) setState(() => _rdLinked = true);
          },
          builder: (context, focused) => Container(
            height: 52,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: LumenTheme.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                  color:
                      focused ? LumenTheme.accent : const Color(0xFF2A2E3A)),
            ),
            child: Row(children: [
              Icon(_rdConnected ? Icons.check_circle : Icons.cloud_outlined,
                  size: 20,
                  color: _rdConnected
                      ? const Color(0xFF35C759)
                      : const Color(0xFF9AA0B0)),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  _rdConnected
                      ? 'Real-Debrid connected'
                      : 'Connect Real-Debrid (enter a code)',
                  style: const TextStyle(fontSize: 14.5),
                ),
              ),
              const Icon(Icons.chevron_right,
                  size: 18, color: Color(0xFF6B7080)),
            ]),
          ),
        ),
        const SizedBox(height: 16),
        const _Hint(
            'Movies & shows stream on demand from Real-Debrid — no playlist '
            'needed. Add an IPTV source any time for live TV.'),
      ],
    );
  }

  /// First-run "how will you watch?" chooser.
  Widget _modeChooser() {
    Widget option({
      required IconData icon,
      required String title,
      required String subtitle,
      required bool debrid,
      bool debridOnly = false,
      bool autofocus = false,
    }) {
      return FocusableItem(
        autofocus: autofocus,
        borderRadius: 18,
        onActivate: () => setState(() {
          _withDebrid = debrid;
          _debridOnly = debridOnly;
        }),
        builder: (context, focused) => Container(
          padding: const EdgeInsets.all(18),
          margin: const EdgeInsets.only(bottom: 12),
          decoration: BoxDecoration(
            color: LumenTheme.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
                color: focused ? LumenTheme.accent : const Color(0xFF2A2E3A)),
          ),
          child: Row(
            children: [
              Container(
                width: 46,
                height: 46,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: LumenTheme.accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(icon, color: LumenTheme.accent, size: 24),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: const TextStyle(
                            fontWeight: FontWeight.w800, fontSize: 15.5)),
                    const SizedBox(height: 3),
                    Text(subtitle,
                        style: const TextStyle(
                            color: Color(0xFF9AA0B0),
                            fontSize: 12.5,
                            height: 1.35)),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right, color: Color(0xFF6B7080)),
            ],
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 6),
        const Text('How will you watch?',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        const SizedBox(height: 14),
        option(
          icon: Icons.cloud_outlined,
          title: 'Real-Debrid',
          subtitle: 'Premium on-demand movies & shows via your Real-Debrid '
              'subscription — no IPTV needed. Add live TV any time later.',
          debrid: true,
          debridOnly: true,
          autofocus: true,
        ),
        option(
          icon: Icons.live_tv,
          title: 'My IPTV provider',
          subtitle: 'Live TV, movies & shows from your M3U or Xtream account.',
          debrid: false,
        ),
        option(
          icon: Icons.workspaces_outlined,
          title: 'IPTV + Real-Debrid',
          subtitle: 'Both: your IPTV library and live channels, plus premium '
              'on-demand streams via Real-Debrid.',
          debrid: true,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final pushed = Navigator.of(context).canPop();
    final firstRun = widget.firstRun;
    // First-run: Back from the M3U/Xtream form returns to the "Welcome to
    // Lumen" chooser instead of leaving setup. (From Settings, Back pops
    // normally.)
    final interceptBack = firstRun && _withDebrid != null;
    return PopScope(
      canPop: !interceptBack,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || _busy) return;
        setState(() {
          _withDebrid = null;
          _debridOnly = false;
          _status = null;
        });
      },
      child: _buildScaffold(context, pushed, firstRun),
    );
  }

  Widget _buildScaffold(BuildContext context, bool pushed, bool firstRun) {
    return Scaffold(
      body: DecoratedBox(
        decoration: const BoxDecoration(gradient: LumenTheme.heroGradient),
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              // Keep the form comfortably narrow on tablets / TV / desktop.
              constraints: const BoxConstraints(maxWidth: 520),
              child: SingleChildScrollView(
                // Scrollable so the on-screen keyboard never covers the field
                // being edited — the focused TextField auto-scrolls into view.
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (pushed)
                      Align(
                        alignment: Alignment.centerRight,
                        child: IconButton(
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(Icons.close),
                        ),
                      ),
                    // Branded header.
                    Container(
                      width: 64,
                      height: 64,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: LumenTheme.accent.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: const Icon(Icons.bolt,
                          color: LumenTheme.accent, size: 34),
                    ),
                    const SizedBox(height: 16),
                    Text(!firstRun ? 'Add a source' : 'Welcome to Lumen',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            fontSize: 26, fontWeight: FontWeight.w900)),
                    const SizedBox(height: 6),
                    Text(
                      !firstRun || (_withDebrid != null && !_debridOnly)
                          ? 'Connect your IPTV provider to start watching. '
                              'Your playlist stays private on your device.'
                          : 'Stream via Real-Debrid, your IPTV provider, or '
                              'both. Everything stays private on your device.',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          color: Color(0xFF9AA0B0),
                          fontSize: 13.5,
                          height: 1.4),
                    ),
                    const SizedBox(height: 22),
                    // First run: choose the watching mode before the form.
                    if (firstRun && _withDebrid == null)
                      _modeChooser()
                    else if (firstRun && _debridOnly)
                      _debridOnlyPane()
                    else ...[
                      // Segmented source-type switch.
                      Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: LumenTheme.surface,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: TabBar(
                          controller: _tab,
                          dividerColor: Colors.transparent,
                          indicatorSize: TabBarIndicatorSize.tab,
                          indicator: BoxDecoration(
                            color: LumenTheme.accent.withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(11),
                          ),
                          labelColor: LumenTheme.accent,
                          unselectedLabelColor: const Color(0xFF8A8F9E),
                          labelStyle: const TextStyle(
                              fontWeight: FontWeight.w700, fontSize: 13.5),
                          tabs: const [
                            Tab(text: 'M3U URL'),
                            Tab(text: 'Xtream Codes'),
                          ],
                        ),
                      ),
                      const SizedBox(height: 18),
                      // Direct swap instead of TabBarView: PageView keeps the
                      // offstage sibling page in the tree and its nested
                      // scrollables broke D-pad traversal (Down from the tab
                      // bar skipped every field straight to the CTA).
                      if (_tab.index == 0) _m3uForm() else _xtreamForm(),
                      const SizedBox(height: 16),
                      if (_withDebrid == true) ...[
                        FocusableItem(
                          borderRadius: 14,
                          onActivate: () async {
                            final ok = await showRdConnectSheet(context, ref);
                            if (ok && mounted) {
                              setState(() => _rdLinked = true);
                            }
                          },
                          builder: (context, focused) => Container(
                            height: 52,
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            decoration: BoxDecoration(
                              color: LumenTheme.surface,
                              borderRadius: BorderRadius.circular(14),
                              border:
                                  Border.all(color: const Color(0xFF2A2E3A)),
                            ),
                            child: Row(children: [
                              Icon(
                                  _rdConnected
                                      ? Icons.check_circle
                                      : Icons.cloud_outlined,
                                  size: 20,
                                  color: _rdConnected
                                      ? const Color(0xFF35C759)
                                      : const Color(0xFF9AA0B0)),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  _rdConnected
                                      ? 'Real-Debrid connected'
                                      : 'Connect Real-Debrid (enter a code)',
                                  style: const TextStyle(fontSize: 14.5),
                                ),
                              ),
                              const Icon(Icons.chevron_right,
                                  size: 18, color: Color(0xFF6B7080)),
                            ]),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                    ],
                    if (_status != null) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 12),
                        decoration: BoxDecoration(
                          color: LumenTheme.surface,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          children: [
                            if (_busy)
                              const SizedBox(
                                width: 16,
                                height: 16,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            else
                              Icon(
                                  _status!.startsWith('Failed')
                                      ? Icons.error_outline
                                      : Icons.info_outline,
                                  size: 18,
                                  color: _status!.startsWith('Failed')
                                      ? LumenTheme.accentWarm
                                      : LumenTheme.accent),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(_status!,
                                  style: const TextStyle(
                                      color: Color(0xFFC7CBD6), fontSize: 13)),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    // Optional start-time step: connect Trakt / Real-Debrid
                    // before ever reaching home. Onboarding only
                    // (in Settings these live as their own rows).
                    if (firstRun && (_debridOnly || _withDebrid != null)) ...[
                      FocusableItem(
                        borderRadius: 14,
                        onActivate: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                              builder: (_) => const SetupAccountsScreen()),
                        ),
                        builder: (context, focused) => Container(
                          height: 52,
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          decoration: BoxDecoration(
                            color: LumenTheme.surface,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                                color: focused
                                    ? LumenTheme.accent
                                    : const Color(0xFF2A2E3A)),
                          ),
                          child: const Row(children: [
                            Icon(Icons.link_rounded,
                                size: 20, color: Color(0xFF9AA0B0)),
                            SizedBox(width: 12),
                            Expanded(
                              child: Text('Connect other accounts (optional)',
                                  style: TextStyle(fontSize: 14.5)),
                            ),
                            Icon(Icons.chevron_right,
                                size: 18, color: Color(0xFF6B7080)),
                          ]),
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (firstRun && _debridOnly)
                      SizedBox(
                        height: 52,
                        child: FilledButton(
                          onPressed:
                              _busy || !_rdConnected ? null : _saveDebridOnly,
                          child: Text(_busy
                              ? 'Setting up…'
                              : (_rdConnected
                                  ? 'Start watching'
                                  : 'Connect Real-Debrid first')),
                        ),
                      )
                    else if (!firstRun || _withDebrid != null)
                      SizedBox(
                        height: 52,
                        child: FilledButton(
                          onPressed: _busy ? null : _save,
                          child: Text(_busy ? 'Syncing…' : 'Add & sync'),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _m3uForm() => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _field(_nameCtl, 'Name (optional)', Icons.label_outline,
              autofocus: true),
          const SizedBox(height: 12),
          _field(_urlCtl, 'http://provider.com/get.php?...', Icons.link,
              keyboard: TextInputType.url),
          const SizedBox(height: 16),
          const _Hint(
              'Paste any M3U/M3U8 playlist URL. Lumen downloads and indexes it '
              'in the background — even 40k+ channels.'),
        ],
      );

  Widget _xtreamForm() => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _field(_nameCtl, 'Name (optional)', Icons.label_outline,
              autofocus: true),
          const SizedBox(height: 12),
          _field(_portalCtl, 'http://host:port', Icons.dns_outlined,
              keyboard: TextInputType.url),
          const SizedBox(height: 12),
          _field(_userCtl, 'Username', Icons.person_outline),
          const SizedBox(height: 12),
          _field(_passCtl, 'Password', Icons.lock_outline, obscure: true),
          const SizedBox(height: 16),
          const _Hint(
              'Lumen calls the Xtream player API to load live channels and '
              'movies, then builds direct play URLs.'),
        ],
      );

  // Navigable tile that opens for editing only when selected/clicked — so the
  // D-pad can always move between fields (see TvTextField).
  Widget _field(TextEditingController c, String hint, IconData icon,
      {bool obscure = false, TextInputType? keyboard, bool autofocus = false}) {
    return TvTextField(
      controller: c,
      hint: hint,
      icon: icon,
      obscure: obscure,
      keyboard: keyboard,
      autofocus: autofocus,
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: LumenTheme.surface,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            const Icon(Icons.info_outline, size: 18, color: LumenTheme.accent),
            const SizedBox(width: 10),
            Expanded(
              child: Text(text,
                  style: const TextStyle(
                      color: Color(0xFF9AA0B0), fontSize: 12.5, height: 1.4)),
            ),
          ],
        ),
      );
}
