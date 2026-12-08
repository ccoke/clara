import 'package:flutter/material.dart';

/// A short form with a pinned action above the keyboard.
class ClaraFormSheet extends StatelessWidget {
  const ClaraFormSheet({
    required this.title,
    required this.actionLabel,
    required this.onSubmit,
    required this.child,
    this.busy = false,
    this.danger = false,
    super.key,
  });

  final String title;
  final String actionLabel;
  final VoidCallback? onSubmit;
  final Widget child;
  final bool busy;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !busy,
      child: AnimatedPadding(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SafeArea(
          top: false,
          child: Align(
            alignment: Alignment.bottomCenter,
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 550),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(22, 0, 10, 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(title, style: theme.textTheme.titleLarge),
                        ),
                        IconButton(
                          tooltip: '关闭',
                          onPressed: busy ? null : () => Navigator.pop(context),
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                  ),
                  Flexible(
                    child: SingleChildScrollView(
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: const EdgeInsets.fromLTRB(22, 0, 22, 8),
                      child: child,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(22, 8, 22, 16),
                    child: FilledButton(
                      style: danger
                          ? FilledButton.styleFrom(
                              backgroundColor: theme.colorScheme.errorContainer,
                              foregroundColor:
                                  theme.colorScheme.onErrorContainer,
                            )
                          : null,
                      onPressed: busy ? null : onSubmit,
                      child: Text(actionLabel),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A form with room to scroll and a pinned action for windows of any width.
class ClaraFormPage extends StatelessWidget {
  const ClaraFormPage({
    required this.title,
    required this.actionLabel,
    required this.onSubmit,
    required this.child,
    this.busy = false,
    super.key,
  });

  final String title;
  final String actionLabel;
  final VoidCallback? onSubmit;
  final Widget child;
  final bool busy;

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: Scaffold(
      appBar: AppBar(title: Text(title)),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    keyboardDismissBehavior:
                        ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
                    child: child,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 14),
                  child: FilledButton(
                    onPressed: busy ? null : onSubmit,
                    child: Text(actionLabel),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class ClaraFormError extends StatelessWidget {
  const ClaraFormError(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Text(
      message,
      style: TextStyle(color: Theme.of(context).colorScheme.error),
    ),
  );
}
