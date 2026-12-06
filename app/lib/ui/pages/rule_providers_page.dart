import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/app_paths.dart';
import '../../state/connection_controller.dart';
import '../app_scope.dart';
import '../theme.dart';
import 'text_viewer_page.dart';
import '../../l10n/l10n.dart';
import '../widgets/app_scaffold.dart';
import '../widgets/section_card.dart';

class RuleProvidersPage extends StatelessWidget {
  const RuleProvidersPage({super.key});

  @override
  Widget build(BuildContext context) {
    final ConnectionController connection = AppScope.of(context).connection;
    return ListenableBuilder(
      listenable: connection,
      builder: (BuildContext context, _) {
        final List<RuleProviderRef> items = connection.ruleProviderRefs();
        final ThemeData theme = Theme.of(context);
        final String rulesDir =
            '${AppPaths.kernelRunDir}${Platform.pathSeparator}ECYCloud-Rules';

        return AppScaffold(
          appBar: AppBar(title: Text(L10n.t('分流规则'))),
          body: items.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      L10n.t('暂无分流规则。连接一次后，规则会下载到运行目录。'),
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyLarge,
                    ),
                  ),
                )
              : ListView(
                  padding: AppTheme.pageScrollPadding,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(left: 4, bottom: 7),
                      child: Text(
                        rulesDir,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Section(
                      children: <Widget>[
                        for (final RuleProviderRef item in items)
                          ListTile(
                            title: Text(item.name),
                            subtitle: Text(item.relativePath),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: () => Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) => TextViewerPage(
                                  title: item.name,
                                  subtitle: item.relativePath,
                                  load: () =>
                                      connection.readRunFile(item.relativePath),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
        );
      },
    );
  }
}
