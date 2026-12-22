/// P2pConnector: config validation + success/failure with a fake session.
/// Never touches the network or fixed ports.
library;

import 'package:dsh_flutter/dsh/p2p_connect.dart';
import 'package:flutter_test/flutter_test.dart';

const String kPsk =
    '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff';

P2pConfig okConfig() => const P2pConfig(
      rendezvousUrl: 'http://127.0.0.1:7443',
      stunHost: '127.0.0.1',
      localPeerId: 'phone-test',
      peerId: 'pc-test',
      pskHex: kPsk,
    );

void main() {
  group('P2pConfig.validate', () {
    test('a complete config is valid', () {
      expect(okConfig().validate(), isNull);
    });
    test('blank PSK is rejected', () {
      final P2pConfig c = const P2pConfig(
        rendezvousUrl: 'http://x',
        stunHost: '',
        localPeerId: 'a',
        peerId: 'b',
        pskHex: '  ',
      );
      expect(c.validate(), 'PSK_MISSING');
    });
    test('wrong PSK length is rejected', () {
      final P2pConfig c = const P2pConfig(
        rendezvousUrl: 'http://x',
        stunHost: '',
        localPeerId: 'a',
        peerId: 'b',
        pskHex: 'abcdef',
      );
      expect(c.validate(), 'PSK_BAD_LENGTH');
    });
    test('non-hex PSK is rejected', () {
      final P2pConfig c = const P2pConfig(
        rendezvousUrl: 'http://x',
        stunHost: '',
        localPeerId: 'a',
        peerId: 'b',
        pskHex:
            'zz112233445566778899aabbccddeeff00112233445566778899aabbccddeeff',
      );
      expect(c.validate(), 'PSK_NOT_HEX');
    });
    test('blank rendezvous is rejected', () {
      final P2pConfig c = const P2pConfig(
        rendezvousUrl: '',
        stunHost: '',
        localPeerId: 'a',
        peerId: 'b',
        pskHex: kPsk,
      );
      expect(c.validate(), 'RENDEZVOUS_MISSING');
    });
  });

  test('messageFor gives user-facing text', () {
    expect(P2pConnector.messageFor('PSK_MISSING').isNotEmpty, isTrue);
    expect(P2pConnector.messageFor('PSK_BAD_LENGTH'), contains('64'));
  });

  test('invalid config throws before opening a session', () async {
    bool opened = false;
    final P2pConnector c = P2pConnector(openSession: () async {
      opened = true;
      throw StateError('should not open');
    });
    expect(
      () => c.connect(const P2pConfig(
        rendezvousUrl: 'http://x',
        stunHost: '',
        localPeerId: 'a',
        peerId: 'b',
        pskHex: '',
      )),
      throwsA(isA<P2pConnectException>()
          .having((P2pConnectException e) => e.code, 'code', 'PSK_MISSING')),
    );
    expect(opened, isFalse,
        reason: 'validate must run before any session is created');
  });
}