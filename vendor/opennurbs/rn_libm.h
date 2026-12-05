/* Forced into every openNURBS file by build.sh: its libm calls go to musl's (lib/librnmath.a), the libm the
   web's rhino3dm wasm carries. Standard headers come first so their own math stays std's. */
#ifndef RN_LIBM_H
#define RN_LIBM_H
#include <math.h>
#ifdef __cplusplus
#include <cmath>
#include <complex>
#include <random>
#include <string>
#include <vector>
#include <algorithm>
#include <memory>
#include <functional>
#include <limits>
#include <atomic>
#include <mutex>
#include <thread>
#include <chrono>
#include <map>
#include <unordered_map>
#include <sstream>
#include <iostream>
extern "C" {
#endif
double rn_sin(double); double rn_cos(double); double rn_tan(double); double rn_asin(double); double rn_acos(double);
double rn_atan(double); double rn_atan2(double, double); double rn_pow(double, double); double rn_exp(double); double rn_log(double);
#ifdef __cplusplus
}
#endif
#define sin rn_sin
#define cos rn_cos
#define tan rn_tan
#define asin rn_asin
#define acos rn_acos
#define atan rn_atan
#define atan2 rn_atan2
#define pow rn_pow
#define exp rn_exp
#define log rn_log
#endif
