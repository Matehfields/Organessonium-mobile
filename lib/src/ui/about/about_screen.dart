import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../config/app_links.dart';
import '../../l10n/app_strings.dart';
import '../widgets/organessonium_logo.dart';

const _githubMark = AssetImage('assets/images/github-mark.png');

class AboutScreen extends StatefulWidget {
  const AboutScreen({super.key});

  @override
  State<AboutScreen> createState() => _AboutScreenState();
}

class _AboutScreenState extends State<AboutScreen> {
  late final Future<PackageInfo> _packageInfo = PackageInfo.fromPlatform();

  Future<void> _openGithub(Uri destination) async {
    final strings = AppStrings.of(context);
    try {
      final opened = await launchUrl(
        destination,
        mode: LaunchMode.externalApplication,
      );
      if (!opened && mounted) {
        _showGithubError(strings);
      }
    } catch (_) {
      if (mounted) {
        _showGithubError(strings);
      }
    }
  }

  Future<void> _openPrivacyPolicy() async {
    final strings = AppStrings.of(context);
    try {
      final opened = await launchUrl(
        AppLinks.privacyPolicy,
        mode: LaunchMode.externalApplication,
      );
      if (!opened && mounted) {
        _showOpenError(strings);
      }
    } catch (_) {
      if (mounted) {
        _showOpenError(strings);
      }
    }
  }

  void _showOpenError(AppLocalizations strings) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(strings.couldNotOpenPrivacyPolicy)));
  }

  void _showGithubError(AppLocalizations strings) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(strings.couldNotOpenGithub)));
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(strings.about)),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final compact = constraints.maxHeight < 560;
                  final hideLogo = constraints.maxHeight < 440;
                  final hideBuildDetails = constraints.maxHeight < 340;
                  final horizontalPadding =
                      constraints.maxWidth > constraints.maxHeight
                      ? 72.0
                      : 24.0;
                  final topPadding = compact ? 16.0 : 40.0;
                  final titleStyle = Theme.of(context).textTheme.headlineSmall
                      ?.copyWith(
                        fontWeight: FontWeight.w700,
                        fontSize: compact ? 22 : null,
                      );
                  return Align(
                    alignment: Alignment.topCenter,
                    child: SingleChildScrollView(
                      padding: EdgeInsets.fromLTRB(
                        horizontalPadding,
                        topPadding,
                        horizontalPadding,
                        12,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (!hideLogo) ...[
                            Center(
                              child: OrganessoniumLogo(
                                size: compact ? 52 : 72,
                                color: colors.onSurface,
                              ),
                            ),
                            SizedBox(height: compact ? 8 : 20),
                          ],
                          Text(
                            strings.appName,
                            textAlign: TextAlign.center,
                            style: titleStyle,
                          ),
                          if (!hideBuildDetails) ...[
                            SizedBox(height: compact ? 6 : 10),
                            FutureBuilder<PackageInfo>(
                              future: _packageInfo,
                              builder: (context, snapshot) {
                                final info = snapshot.data;
                                if (info == null) {
                                  return const SizedBox(height: 48);
                                }
                                return Column(
                                  children: [
                                    Text(
                                      strings.versionLabel(info.version),
                                      style: TextStyle(
                                        color: colors.onSurfaceVariant,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      strings.buildLabel(info.buildNumber),
                                      style: TextStyle(
                                        color: colors.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                            SizedBox(height: compact ? 16 : 32),
                          ] else
                            const SizedBox(height: 8),
                          const Divider(),
                          ListTile(
                            dense: compact,
                            visualDensity: compact
                                ? VisualDensity.compact
                                : null,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 4,
                            ),
                            leading: const Icon(Icons.privacy_tip_outlined),
                            title: Text(strings.privacyPolicy),
                            subtitle: Text(AppLinks.privacyPolicy.host),
                            trailing: const Icon(Icons.open_in_new),
                            onTap: _openPrivacyPolicy,
                          ),
                          ListTile(
                            dense: compact,
                            visualDensity: compact
                                ? VisualDensity.compact
                                : null,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 4,
                            ),
                            leading: const ImageIcon(_githubMark),
                            title: Text(strings.githubProject),
                            subtitle: Text(
                              AppLinks.githubProject.pathSegments.join('/'),
                            ),
                            trailing: const Icon(Icons.open_in_new),
                            onTap: () => _openGithub(AppLinks.githubProject),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            _AboutFooter(
              onOpenGithub: () => _openGithub(AppLinks.githubProfile),
            ),
          ],
        ),
      ),
    );
  }
}

class _AboutFooter extends StatelessWidget {
  const _AboutFooter({required this.onOpenGithub});

  final VoidCallback onOpenGithub;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final strings = AppStrings.of(context);
    final brandColor = theme.colorScheme.brightness == Brightness.dark
        ? const Color(0xFFC4B5FD)
        : const Color(0xFF6750A4);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text.rich(
            TextSpan(
              children: [
                TextSpan(text: '${strings.madeBy} '),
                TextSpan(
                  text: 'Matehfields',
                  style: TextStyle(
                    color: brandColor,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          IconButton(
            key: const Key('about_github'),
            tooltip: strings.github,
            onPressed: onOpenGithub,
            icon: const ImageIcon(_githubMark),
            iconSize: 22,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ],
      ),
    );
  }
}
