Pod::Spec.new do |s|
  s.name           = 'ThirstrMldsa'
  s.version        = '1.0.0'
  s.summary        = 'ML-DSA-65 (FIPS 204) signatures for Thirstr chats, native C (mldsa-native).'
  s.description    = 'EN-24 PQ-01 (D-28 Q1 = full PQ): MLS signatures with ML-DSA-65 on the phone. mldsa-native v2.1.0, portable C, one compilation unit.'
  s.author         = 'Thirstr'
  s.homepage       = 'https://thirstr.fun'
  s.license        = { :type => 'Apache-2.0 OR ISC OR MIT (mldsa-native); Proprietary (glue)' }
  s.platforms      = { :ios => '15.1' }
  s.source         = { :git => '' }
  s.static_framework = true
  s.dependency 'ExpoModulesCore'
  # Only the wrapper is compiled; it #includes the whole mldsa-native C tree.
  s.source_files   = 'ios/**/*.swift', 'cpp/thirstr_mldsa.{h,c}'
  s.public_header_files = 'cpp/thirstr_mldsa.h'
  s.preserve_paths = 'cpp/mldsa/**/*'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'HEADER_SEARCH_PATHS' => '"${PODS_TARGET_SRCROOT}/cpp" "${PODS_TARGET_SRCROOT}/cpp/mldsa"',
    'GCC_OPTIMIZATION_LEVEL' => '3'
  }
end
