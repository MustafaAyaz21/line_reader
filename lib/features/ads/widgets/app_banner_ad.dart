import 'package:flutter/material.dart';

import '../../auth/controllers/auth_controller.dart';

/// Reklam alanı konumlandırması (üst ya da alt).
enum AppBannerPlacement {
  top,
  bottom,
}

/// Kişisel / Arkadaş Grubu sürümünde tüm reklam alanları kapalıdır (0 piksel).
class AppBannerAd extends StatelessWidget {
  const AppBannerAd({
    super.key,
    required this.authController,
    this.placement = AppBannerPlacement.bottom,
    this.customHeadline,
    this.customBody,
    this.customActionText,
    this.onActionPressed,
    this.showBadge = true,
  });

  final AuthController authController;
  final AppBannerPlacement placement;

  final String? customHeadline;
  final String? customBody;
  final String? customActionText;
  final VoidCallback? onActionPressed;
  final bool showBadge;

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
