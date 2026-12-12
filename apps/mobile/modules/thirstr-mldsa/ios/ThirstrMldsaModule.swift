import ExpoModulesCore

// EN-24 PQ-01 (D-28 Q1 = full PQ): ML-DSA-65 for MLS signatures, native C (cpp/thirstr_mldsa.c).
// Same key and signature bytes as @noble/post-quantum (FIPS 204), so either side can verify.
// Synchronous: a sign is well under 5 ms on old phones, cheaper than an async hop.
public class ThirstrMldsaModule: Module {
  public func definition() -> ModuleDefinition {
    Name("ThirstrMldsa")

    // pk (1952) ‖ sk (4032) from a 32-byte seed.
    Function("keypair") { (seed: Data) throws -> Data in
      guard seed.count == Int(THIRSTR_MLDSA65_SEED) else { throw MldsaException("seed") }
      var pk = [UInt8](repeating: 0, count: Int(THIRSTR_MLDSA65_PK))
      var sk = [UInt8](repeating: 0, count: Int(THIRSTR_MLDSA65_SK))
      let r = seed.withUnsafeBytes { s in
        thirstr_mldsa65_keypair(s.bindMemory(to: UInt8.self).baseAddress!, &pk, &sk)
      }
      guard r == 0 else { throw MldsaException("keypair") }
      defer { sk.withUnsafeMutableBytes { memset_s($0.baseAddress, $0.count, 0, $0.count) } }
      return Data(pk + sk)
    }

    Function("sign") { (sk: Data, msg: Data) throws -> Data in
      guard sk.count == Int(THIRSTR_MLDSA65_SK) else { throw MldsaException("sk") }
      var sig = [UInt8](repeating: 0, count: Int(THIRSTR_MLDSA65_SIG))
      let r = sk.withUnsafeBytes { k in
        msg.withUnsafeBytes { m in
          thirstr_mldsa65_sign(&sig, m.bindMemory(to: UInt8.self).baseAddress, msg.count, k.bindMemory(to: UInt8.self).baseAddress!)
        }
      }
      guard r == 0 else { throw MldsaException("sign") }
      return Data(sig)
    }

    Function("verify") { (pk: Data, msg: Data, sig: Data) -> Bool in
      guard pk.count == Int(THIRSTR_MLDSA65_PK), sig.count == Int(THIRSTR_MLDSA65_SIG) else { return false }
      return pk.withUnsafeBytes { p in
        msg.withUnsafeBytes { m in
          sig.withUnsafeBytes { s in
            thirstr_mldsa65_verify(s.bindMemory(to: UInt8.self).baseAddress!, m.bindMemory(to: UInt8.self).baseAddress, msg.count, p.bindMemory(to: UInt8.self).baseAddress!) == 0
          }
        }
      }
    }
  }
}

final class MldsaException: GenericException<String> {
  override var reason: String { "ML-DSA-65 \(param) failed" }
}
