# The floating-point flags both builds share (build.sh, build_wasm.sh): no fused multiply-adds, and libm calls left as
# calls (no folding, no sincos or exp10 substitution), so the Mac and the wasm evaluate the same expressions alike.
MATH_FNS=(sin cos tan asin acos atan atan2 sinh cosh tanh asinh acosh atanh exp exp2 exp10 expm1 log log10 log2 log1p pow cbrt
          hypot fmod sincos)
MATHFLAGS="-ffp-contract=off"
for f in $MATH_FNS; do MATHFLAGS+=" -fno-builtin-$f -fno-builtin-${f}f"; done
