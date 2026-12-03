// Tests unitaires et de logique utilitaire pour l'application Kotizz (wonn).

import 'package:flutter_test/flutter_test.dart';
import 'package:wonn/utils/format_utils.dart';

void main() {
  test('extractInitials gère les noms vides, courts et multi-espaces sans RangeError', () {
    expect(extractInitials(null), 'U');
    expect(extractInitials('   '), 'U');
    expect(extractInitials('A'), 'A');
    expect(extractInitials('Al'), 'AL');
    expect(extractInitials('Jean  Pierre'), 'JP');
    expect(extractInitials('  Marie   Claire  '), 'MC');
  });

  test('normalizeWhatsAppLink accepte et rejette les liens correctement', () {
    expect(
      normalizeWhatsAppLink('https://chat.whatsapp.com/abc123'),
      'https://chat.whatsapp.com/abc123',
    );
    expect(
      normalizeWhatsAppLink('https://wa.me/50912345678'),
      'https://wa.me/50912345678',
    );
    expect(normalizeWhatsAppLink('https://example.com/test'), isNull);
    expect(normalizeWhatsAppLink('https://evil-whatsapp.example.com/x'), isNull);
    expect(normalizeWhatsAppLink('not-a-url'), isNull);
    expect(normalizeWhatsAppLink(null), isNull);
  });
}
