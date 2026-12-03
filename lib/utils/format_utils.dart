import 'package:supabase_flutter/supabase_flutter.dart';

/// Extrait jusqu'à 2 initiales de manière sûre (sans risque de RangeError).
String extractInitials(String? rawName, {String fallback = 'U'}) {
  final trimmed = (rawName ?? '').trim();
  if (trimmed.isEmpty) return fallback;

  final parts = trimmed
      .split(RegExp(r'\s+'))
      .where((p) => p.isNotEmpty)
      .toList();

  if (parts.length >= 2) {
    return '${parts[0][0]}${parts[1][0]}'.toUpperCase();
  }
  final first = parts.first;
  return first.substring(0, first.length >= 2 ? 2 : 1).toUpperCase();
}

/// Valide et normalise un lien de groupe WhatsApp (`whatsapp.com` ou `wa.me`).
String? normalizeWhatsAppLink(String? rawLink) {
  final trimmed = rawLink?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;

  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;

  final host = uri.host.toLowerCase();
  if (!host.contains('whatsapp.com') && host != 'wa.me') return null;

  return uri.toString();
}

/// Envoie une alerte in-app de manière sécurisée via la RPC `create_alert`.
Future<void> sendGroupAlert({
  required String userId,
  required String groupId,
  required String title,
  required String body,
  String type = 'system',
  String? dedupeKey,
}) async {
  final client = Supabase.instance.client;
  try {
    await client.rpc(
      'create_alert',
      params: {
        'p_user_id': userId,
        'p_group_id': groupId,
        'p_type': type,
        'p_title': title,
        'p_body': body,
        if (dedupeKey != null) 'p_dedupe_key': dedupeKey,
      },
    );
  } catch (_) {
    // Fallback si la RPC create_alert n'a pas encore été déployée
    try {
      await client.from('alerts').insert({
        'user_id': userId,
        'group_id': groupId,
        'type': type,
        'title': title,
        'body': body,
        'is_read': false,
        if (dedupeKey != null) 'dedupe_key': dedupeKey,
      });
    } catch (_) {}
  }
}
