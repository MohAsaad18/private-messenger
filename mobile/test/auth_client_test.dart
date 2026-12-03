import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:private_messenger/network/auth_client.dart';

void main() {
  Future<List<int>> publicKey(List<int> identity) async =>
      (await (await AuthClient.deriveKeyPair(identity)).extractPublicKey()).bytes;

  final identity = List<int>.generate(32, (i) => i);

  test('the same identity key always derives the same auth key', () async {
    // This is what lets a recovery phrase restore access to an id.
    expect(await publicKey(identity), await publicKey(List.of(identity)));
  });

  test('different identity keys derive different auth keys', () async {
    final other = List<int>.of(identity)..[0] = 99;
    expect(await publicKey(identity), isNot(await publicKey(other)));
  });

  test('the auth key is not the identity key itself', () async {
    final seed = await (await AuthClient.deriveKeyPair(identity)).extractPrivateKeyBytes();
    expect(seed, isNot(identity));
  });

  test('signatures verify against the derived public key', () async {
    final pair = await AuthClient.deriveKeyPair(identity);
    final message = AuthClient.signingMessage('someid', 'nonce').codeUnits;
    final signature = await Ed25519().sign(message, keyPair: pair);
    expect(await Ed25519().verify(message, signature: signature), isTrue);
  });
}
