package app.thirstr.mldsa

import expo.modules.kotlin.exception.CodedException
import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition

// EN-24 PQ-01 (D-28 Q1 = full PQ): ML-DSA-65 for MLS signatures, native C through JNI.
// Same bytes as @noble/post-quantum (FIPS 204). Synchronous: a sign is a few ms on low-end phones.
internal object Mldsa {
  init {
    System.loadLibrary("thirstr_mldsa")
  }

  @JvmStatic external fun keypair(seed: ByteArray): ByteArray?
  @JvmStatic external fun sign(sk: ByteArray, msg: ByteArray): ByteArray?
  @JvmStatic external fun verify(pk: ByteArray, msg: ByteArray, sig: ByteArray): Boolean
}

class ThirstrMldsaModule : Module() {
  override fun definition() = ModuleDefinition {
    Name("ThirstrMldsa")

    // pk (1952) ‖ sk (4032) from a 32-byte seed.
    Function("keypair") { seed: ByteArray ->
      Mldsa.keypair(seed) ?: throw CodedException("ERR_MLDSA", "ML-DSA-65 keypair failed", null)
    }

    Function("sign") { sk: ByteArray, msg: ByteArray ->
      Mldsa.sign(sk, msg) ?: throw CodedException("ERR_MLDSA", "ML-DSA-65 sign failed", null)
    }

    Function("verify") { pk: ByteArray, msg: ByteArray, sig: ByteArray ->
      Mldsa.verify(pk, msg, sig)
    }
  }
}
