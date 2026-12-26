//! Unicode 15.0 case mapping (matching Python `str` ops for templates/feeds)
//! and code-point helpers. Applies 1:1 + Python expansion mappings (e.g. ß→SS)
//! and preserves invalid bytes verbatim. ASCII-only protocol tokens should keep
//! using `std.ascii`.

const std = @import("std");

const CaseRange = packed struct(u64) { lo: u21, hi: u21, dst_lo: u21, step2: bool };
const Range2 = struct { lo: u21, hi: u21 };
const Expansion = struct { cp: u21, offset: u16, len: u8 };

const upper_simple = [_]CaseRange{ .{ .lo = 97, .hi = 122, .dst_lo = 65, .step2 = false }, .{ .lo = 181, .hi = 181, .dst_lo = 924, .step2 = false }, .{ .lo = 224, .hi = 246, .dst_lo = 192, .step2 = false }, .{ .lo = 248, .hi = 254, .dst_lo = 216, .step2 = false }, .{ .lo = 255, .hi = 255, .dst_lo = 376, .step2 = false }, .{ .lo = 257, .hi = 303, .dst_lo = 256, .step2 = true }, .{ .lo = 305, .hi = 305, .dst_lo = 73, .step2 = false }, .{ .lo = 307, .hi = 311, .dst_lo = 306, .step2 = true }, .{ .lo = 314, .hi = 328, .dst_lo = 313, .step2 = true }, .{ .lo = 331, .hi = 375, .dst_lo = 330, .step2 = true }, .{ .lo = 378, .hi = 382, .dst_lo = 377, .step2 = true }, .{ .lo = 383, .hi = 383, .dst_lo = 83, .step2 = false }, .{ .lo = 384, .hi = 384, .dst_lo = 579, .step2 = false }, .{ .lo = 387, .hi = 389, .dst_lo = 386, .step2 = true }, .{ .lo = 392, .hi = 392, .dst_lo = 391, .step2 = false }, .{ .lo = 396, .hi = 396, .dst_lo = 395, .step2 = false }, .{ .lo = 402, .hi = 402, .dst_lo = 401, .step2 = false }, .{ .lo = 405, .hi = 405, .dst_lo = 502, .step2 = false }, .{ .lo = 409, .hi = 409, .dst_lo = 408, .step2 = false }, .{ .lo = 410, .hi = 410, .dst_lo = 573, .step2 = false }, .{ .lo = 414, .hi = 414, .dst_lo = 544, .step2 = false }, .{ .lo = 417, .hi = 421, .dst_lo = 416, .step2 = true }, .{ .lo = 424, .hi = 424, .dst_lo = 423, .step2 = false }, .{ .lo = 429, .hi = 429, .dst_lo = 428, .step2 = false }, .{ .lo = 432, .hi = 432, .dst_lo = 431, .step2 = false }, .{ .lo = 436, .hi = 438, .dst_lo = 435, .step2 = true }, .{ .lo = 441, .hi = 441, .dst_lo = 440, .step2 = false }, .{ .lo = 445, .hi = 445, .dst_lo = 444, .step2 = false }, .{ .lo = 447, .hi = 447, .dst_lo = 503, .step2 = false }, .{ .lo = 453, .hi = 453, .dst_lo = 452, .step2 = false }, .{ .lo = 454, .hi = 454, .dst_lo = 452, .step2 = false }, .{ .lo = 456, .hi = 456, .dst_lo = 455, .step2 = false }, .{ .lo = 457, .hi = 457, .dst_lo = 455, .step2 = false }, .{ .lo = 459, .hi = 459, .dst_lo = 458, .step2 = false }, .{ .lo = 460, .hi = 460, .dst_lo = 458, .step2 = false }, .{ .lo = 462, .hi = 476, .dst_lo = 461, .step2 = true }, .{ .lo = 477, .hi = 477, .dst_lo = 398, .step2 = false }, .{ .lo = 479, .hi = 495, .dst_lo = 478, .step2 = true }, .{ .lo = 498, .hi = 498, .dst_lo = 497, .step2 = false }, .{ .lo = 499, .hi = 499, .dst_lo = 497, .step2 = false }, .{ .lo = 501, .hi = 501, .dst_lo = 500, .step2 = false }, .{ .lo = 505, .hi = 543, .dst_lo = 504, .step2 = true }, .{ .lo = 547, .hi = 563, .dst_lo = 546, .step2 = true }, .{ .lo = 572, .hi = 572, .dst_lo = 571, .step2 = false }, .{ .lo = 575, .hi = 576, .dst_lo = 11390, .step2 = false }, .{ .lo = 578, .hi = 578, .dst_lo = 577, .step2 = false }, .{ .lo = 583, .hi = 591, .dst_lo = 582, .step2 = true }, .{ .lo = 592, .hi = 592, .dst_lo = 11375, .step2 = false }, .{ .lo = 593, .hi = 593, .dst_lo = 11373, .step2 = false }, .{ .lo = 594, .hi = 594, .dst_lo = 11376, .step2 = false }, .{ .lo = 595, .hi = 595, .dst_lo = 385, .step2 = false }, .{ .lo = 596, .hi = 596, .dst_lo = 390, .step2 = false }, .{ .lo = 598, .hi = 599, .dst_lo = 393, .step2 = false }, .{ .lo = 601, .hi = 601, .dst_lo = 399, .step2 = false }, .{ .lo = 603, .hi = 603, .dst_lo = 400, .step2 = false }, .{ .lo = 604, .hi = 604, .dst_lo = 42923, .step2 = false }, .{ .lo = 608, .hi = 608, .dst_lo = 403, .step2 = false }, .{ .lo = 609, .hi = 609, .dst_lo = 42924, .step2 = false }, .{ .lo = 611, .hi = 611, .dst_lo = 404, .step2 = false }, .{ .lo = 613, .hi = 613, .dst_lo = 42893, .step2 = false }, .{ .lo = 614, .hi = 614, .dst_lo = 42922, .step2 = false }, .{ .lo = 616, .hi = 616, .dst_lo = 407, .step2 = false }, .{ .lo = 617, .hi = 617, .dst_lo = 406, .step2 = false }, .{ .lo = 618, .hi = 618, .dst_lo = 42926, .step2 = false }, .{ .lo = 619, .hi = 619, .dst_lo = 11362, .step2 = false }, .{ .lo = 620, .hi = 620, .dst_lo = 42925, .step2 = false }, .{ .lo = 623, .hi = 623, .dst_lo = 412, .step2 = false }, .{ .lo = 625, .hi = 625, .dst_lo = 11374, .step2 = false }, .{ .lo = 626, .hi = 626, .dst_lo = 413, .step2 = false }, .{ .lo = 629, .hi = 629, .dst_lo = 415, .step2 = false }, .{ .lo = 637, .hi = 637, .dst_lo = 11364, .step2 = false }, .{ .lo = 640, .hi = 640, .dst_lo = 422, .step2 = false }, .{ .lo = 642, .hi = 642, .dst_lo = 42949, .step2 = false }, .{ .lo = 643, .hi = 643, .dst_lo = 425, .step2 = false }, .{ .lo = 647, .hi = 647, .dst_lo = 42929, .step2 = false }, .{ .lo = 648, .hi = 648, .dst_lo = 430, .step2 = false }, .{ .lo = 649, .hi = 649, .dst_lo = 580, .step2 = false }, .{ .lo = 650, .hi = 651, .dst_lo = 433, .step2 = false }, .{ .lo = 652, .hi = 652, .dst_lo = 581, .step2 = false }, .{ .lo = 658, .hi = 658, .dst_lo = 439, .step2 = false }, .{ .lo = 669, .hi = 669, .dst_lo = 42930, .step2 = false }, .{ .lo = 670, .hi = 670, .dst_lo = 42928, .step2 = false }, .{ .lo = 837, .hi = 837, .dst_lo = 921, .step2 = false }, .{ .lo = 881, .hi = 883, .dst_lo = 880, .step2 = true }, .{ .lo = 887, .hi = 887, .dst_lo = 886, .step2 = false }, .{ .lo = 891, .hi = 893, .dst_lo = 1021, .step2 = false }, .{ .lo = 940, .hi = 940, .dst_lo = 902, .step2 = false }, .{ .lo = 941, .hi = 943, .dst_lo = 904, .step2 = false }, .{ .lo = 945, .hi = 961, .dst_lo = 913, .step2 = false }, .{ .lo = 962, .hi = 962, .dst_lo = 931, .step2 = false }, .{ .lo = 963, .hi = 971, .dst_lo = 931, .step2 = false }, .{ .lo = 972, .hi = 972, .dst_lo = 908, .step2 = false }, .{ .lo = 973, .hi = 974, .dst_lo = 910, .step2 = false }, .{ .lo = 976, .hi = 976, .dst_lo = 914, .step2 = false }, .{ .lo = 977, .hi = 977, .dst_lo = 920, .step2 = false }, .{ .lo = 981, .hi = 981, .dst_lo = 934, .step2 = false }, .{ .lo = 982, .hi = 982, .dst_lo = 928, .step2 = false }, .{ .lo = 983, .hi = 983, .dst_lo = 975, .step2 = false }, .{ .lo = 985, .hi = 1007, .dst_lo = 984, .step2 = true }, .{ .lo = 1008, .hi = 1008, .dst_lo = 922, .step2 = false }, .{ .lo = 1009, .hi = 1009, .dst_lo = 929, .step2 = false }, .{ .lo = 1010, .hi = 1010, .dst_lo = 1017, .step2 = false }, .{ .lo = 1011, .hi = 1011, .dst_lo = 895, .step2 = false }, .{ .lo = 1013, .hi = 1013, .dst_lo = 917, .step2 = false }, .{ .lo = 1016, .hi = 1016, .dst_lo = 1015, .step2 = false }, .{ .lo = 1019, .hi = 1019, .dst_lo = 1018, .step2 = false }, .{ .lo = 1072, .hi = 1103, .dst_lo = 1040, .step2 = false }, .{ .lo = 1104, .hi = 1119, .dst_lo = 1024, .step2 = false }, .{ .lo = 1121, .hi = 1153, .dst_lo = 1120, .step2 = true }, .{ .lo = 1163, .hi = 1215, .dst_lo = 1162, .step2 = true }, .{ .lo = 1218, .hi = 1230, .dst_lo = 1217, .step2 = true }, .{ .lo = 1231, .hi = 1231, .dst_lo = 1216, .step2 = false }, .{ .lo = 1233, .hi = 1327, .dst_lo = 1232, .step2 = true }, .{ .lo = 1377, .hi = 1414, .dst_lo = 1329, .step2 = false }, .{ .lo = 4304, .hi = 4346, .dst_lo = 7312, .step2 = false }, .{ .lo = 4349, .hi = 4351, .dst_lo = 7357, .step2 = false }, .{ .lo = 5112, .hi = 5117, .dst_lo = 5104, .step2 = false }, .{ .lo = 7296, .hi = 7296, .dst_lo = 1042, .step2 = false }, .{ .lo = 7297, .hi = 7297, .dst_lo = 1044, .step2 = false }, .{ .lo = 7298, .hi = 7298, .dst_lo = 1054, .step2 = false }, .{ .lo = 7299, .hi = 7300, .dst_lo = 1057, .step2 = false }, .{ .lo = 7301, .hi = 7301, .dst_lo = 1058, .step2 = false }, .{ .lo = 7302, .hi = 7302, .dst_lo = 1066, .step2 = false }, .{ .lo = 7303, .hi = 7303, .dst_lo = 1122, .step2 = false }, .{ .lo = 7304, .hi = 7304, .dst_lo = 42570, .step2 = false }, .{ .lo = 7545, .hi = 7545, .dst_lo = 42877, .step2 = false }, .{ .lo = 7549, .hi = 7549, .dst_lo = 11363, .step2 = false }, .{ .lo = 7566, .hi = 7566, .dst_lo = 42950, .step2 = false }, .{ .lo = 7681, .hi = 7829, .dst_lo = 7680, .step2 = true }, .{ .lo = 7835, .hi = 7835, .dst_lo = 7776, .step2 = false }, .{ .lo = 7841, .hi = 7935, .dst_lo = 7840, .step2 = true }, .{ .lo = 7936, .hi = 7943, .dst_lo = 7944, .step2 = false }, .{ .lo = 7952, .hi = 7957, .dst_lo = 7960, .step2 = false }, .{ .lo = 7968, .hi = 7975, .dst_lo = 7976, .step2 = false }, .{ .lo = 7984, .hi = 7991, .dst_lo = 7992, .step2 = false }, .{ .lo = 8000, .hi = 8005, .dst_lo = 8008, .step2 = false }, .{ .lo = 8017, .hi = 8023, .dst_lo = 8025, .step2 = true }, .{ .lo = 8032, .hi = 8039, .dst_lo = 8040, .step2 = false }, .{ .lo = 8048, .hi = 8049, .dst_lo = 8122, .step2 = false }, .{ .lo = 8050, .hi = 8053, .dst_lo = 8136, .step2 = false }, .{ .lo = 8054, .hi = 8055, .dst_lo = 8154, .step2 = false }, .{ .lo = 8056, .hi = 8057, .dst_lo = 8184, .step2 = false }, .{ .lo = 8058, .hi = 8059, .dst_lo = 8170, .step2 = false }, .{ .lo = 8060, .hi = 8061, .dst_lo = 8186, .step2 = false }, .{ .lo = 8112, .hi = 8113, .dst_lo = 8120, .step2 = false }, .{ .lo = 8126, .hi = 8126, .dst_lo = 921, .step2 = false }, .{ .lo = 8144, .hi = 8145, .dst_lo = 8152, .step2 = false }, .{ .lo = 8160, .hi = 8161, .dst_lo = 8168, .step2 = false }, .{ .lo = 8165, .hi = 8165, .dst_lo = 8172, .step2 = false }, .{ .lo = 8526, .hi = 8526, .dst_lo = 8498, .step2 = false }, .{ .lo = 8560, .hi = 8575, .dst_lo = 8544, .step2 = false }, .{ .lo = 8580, .hi = 8580, .dst_lo = 8579, .step2 = false }, .{ .lo = 9424, .hi = 9449, .dst_lo = 9398, .step2 = false }, .{ .lo = 11312, .hi = 11359, .dst_lo = 11264, .step2 = false }, .{ .lo = 11361, .hi = 11361, .dst_lo = 11360, .step2 = false }, .{ .lo = 11365, .hi = 11365, .dst_lo = 570, .step2 = false }, .{ .lo = 11366, .hi = 11366, .dst_lo = 574, .step2 = false }, .{ .lo = 11368, .hi = 11372, .dst_lo = 11367, .step2 = true }, .{ .lo = 11379, .hi = 11379, .dst_lo = 11378, .step2 = false }, .{ .lo = 11382, .hi = 11382, .dst_lo = 11381, .step2 = false }, .{ .lo = 11393, .hi = 11491, .dst_lo = 11392, .step2 = true }, .{ .lo = 11500, .hi = 11502, .dst_lo = 11499, .step2 = true }, .{ .lo = 11507, .hi = 11507, .dst_lo = 11506, .step2 = false }, .{ .lo = 11520, .hi = 11557, .dst_lo = 4256, .step2 = false }, .{ .lo = 11559, .hi = 11559, .dst_lo = 4295, .step2 = false }, .{ .lo = 11565, .hi = 11565, .dst_lo = 4301, .step2 = false }, .{ .lo = 42561, .hi = 42605, .dst_lo = 42560, .step2 = true }, .{ .lo = 42625, .hi = 42651, .dst_lo = 42624, .step2 = true }, .{ .lo = 42787, .hi = 42799, .dst_lo = 42786, .step2 = true }, .{ .lo = 42803, .hi = 42863, .dst_lo = 42802, .step2 = true }, .{ .lo = 42874, .hi = 42876, .dst_lo = 42873, .step2 = true }, .{ .lo = 42879, .hi = 42887, .dst_lo = 42878, .step2 = true }, .{ .lo = 42892, .hi = 42892, .dst_lo = 42891, .step2 = false }, .{ .lo = 42897, .hi = 42899, .dst_lo = 42896, .step2 = true }, .{ .lo = 42900, .hi = 42900, .dst_lo = 42948, .step2 = false }, .{ .lo = 42903, .hi = 42921, .dst_lo = 42902, .step2 = true }, .{ .lo = 42933, .hi = 42947, .dst_lo = 42932, .step2 = true }, .{ .lo = 42952, .hi = 42954, .dst_lo = 42951, .step2 = true }, .{ .lo = 42961, .hi = 42961, .dst_lo = 42960, .step2 = false }, .{ .lo = 42967, .hi = 42969, .dst_lo = 42966, .step2 = true }, .{ .lo = 42998, .hi = 42998, .dst_lo = 42997, .step2 = false }, .{ .lo = 43859, .hi = 43859, .dst_lo = 42931, .step2 = false }, .{ .lo = 43888, .hi = 43967, .dst_lo = 5024, .step2 = false }, .{ .lo = 65345, .hi = 65370, .dst_lo = 65313, .step2 = false }, .{ .lo = 66600, .hi = 66639, .dst_lo = 66560, .step2 = false }, .{ .lo = 66776, .hi = 66811, .dst_lo = 66736, .step2 = false }, .{ .lo = 66967, .hi = 66977, .dst_lo = 66928, .step2 = false }, .{ .lo = 66979, .hi = 66993, .dst_lo = 66940, .step2 = false }, .{ .lo = 66995, .hi = 67001, .dst_lo = 66956, .step2 = false }, .{ .lo = 67003, .hi = 67004, .dst_lo = 66964, .step2 = false }, .{ .lo = 68800, .hi = 68850, .dst_lo = 68736, .step2 = false }, .{ .lo = 71872, .hi = 71903, .dst_lo = 71840, .step2 = false }, .{ .lo = 93792, .hi = 93823, .dst_lo = 93760, .step2 = false }, .{ .lo = 125218, .hi = 125251, .dst_lo = 125184, .step2 = false } };
const lower_simple = [_]CaseRange{ .{ .lo = 65, .hi = 90, .dst_lo = 97, .step2 = false }, .{ .lo = 192, .hi = 214, .dst_lo = 224, .step2 = false }, .{ .lo = 216, .hi = 222, .dst_lo = 248, .step2 = false }, .{ .lo = 256, .hi = 302, .dst_lo = 257, .step2 = true }, .{ .lo = 306, .hi = 310, .dst_lo = 307, .step2 = true }, .{ .lo = 313, .hi = 327, .dst_lo = 314, .step2 = true }, .{ .lo = 330, .hi = 374, .dst_lo = 331, .step2 = true }, .{ .lo = 376, .hi = 376, .dst_lo = 255, .step2 = false }, .{ .lo = 377, .hi = 381, .dst_lo = 378, .step2 = true }, .{ .lo = 385, .hi = 385, .dst_lo = 595, .step2 = false }, .{ .lo = 386, .hi = 388, .dst_lo = 387, .step2 = true }, .{ .lo = 390, .hi = 390, .dst_lo = 596, .step2 = false }, .{ .lo = 391, .hi = 391, .dst_lo = 392, .step2 = false }, .{ .lo = 393, .hi = 394, .dst_lo = 598, .step2 = false }, .{ .lo = 395, .hi = 395, .dst_lo = 396, .step2 = false }, .{ .lo = 398, .hi = 398, .dst_lo = 477, .step2 = false }, .{ .lo = 399, .hi = 399, .dst_lo = 601, .step2 = false }, .{ .lo = 400, .hi = 400, .dst_lo = 603, .step2 = false }, .{ .lo = 401, .hi = 401, .dst_lo = 402, .step2 = false }, .{ .lo = 403, .hi = 403, .dst_lo = 608, .step2 = false }, .{ .lo = 404, .hi = 404, .dst_lo = 611, .step2 = false }, .{ .lo = 406, .hi = 406, .dst_lo = 617, .step2 = false }, .{ .lo = 407, .hi = 407, .dst_lo = 616, .step2 = false }, .{ .lo = 408, .hi = 408, .dst_lo = 409, .step2 = false }, .{ .lo = 412, .hi = 412, .dst_lo = 623, .step2 = false }, .{ .lo = 413, .hi = 413, .dst_lo = 626, .step2 = false }, .{ .lo = 415, .hi = 415, .dst_lo = 629, .step2 = false }, .{ .lo = 416, .hi = 420, .dst_lo = 417, .step2 = true }, .{ .lo = 422, .hi = 422, .dst_lo = 640, .step2 = false }, .{ .lo = 423, .hi = 423, .dst_lo = 424, .step2 = false }, .{ .lo = 425, .hi = 425, .dst_lo = 643, .step2 = false }, .{ .lo = 428, .hi = 428, .dst_lo = 429, .step2 = false }, .{ .lo = 430, .hi = 430, .dst_lo = 648, .step2 = false }, .{ .lo = 431, .hi = 431, .dst_lo = 432, .step2 = false }, .{ .lo = 433, .hi = 434, .dst_lo = 650, .step2 = false }, .{ .lo = 435, .hi = 437, .dst_lo = 436, .step2 = true }, .{ .lo = 439, .hi = 439, .dst_lo = 658, .step2 = false }, .{ .lo = 440, .hi = 440, .dst_lo = 441, .step2 = false }, .{ .lo = 444, .hi = 444, .dst_lo = 445, .step2 = false }, .{ .lo = 452, .hi = 452, .dst_lo = 454, .step2 = false }, .{ .lo = 453, .hi = 453, .dst_lo = 454, .step2 = false }, .{ .lo = 455, .hi = 455, .dst_lo = 457, .step2 = false }, .{ .lo = 456, .hi = 456, .dst_lo = 457, .step2 = false }, .{ .lo = 458, .hi = 458, .dst_lo = 460, .step2 = false }, .{ .lo = 459, .hi = 475, .dst_lo = 460, .step2 = true }, .{ .lo = 478, .hi = 494, .dst_lo = 479, .step2 = true }, .{ .lo = 497, .hi = 497, .dst_lo = 499, .step2 = false }, .{ .lo = 498, .hi = 500, .dst_lo = 499, .step2 = true }, .{ .lo = 502, .hi = 502, .dst_lo = 405, .step2 = false }, .{ .lo = 503, .hi = 503, .dst_lo = 447, .step2 = false }, .{ .lo = 504, .hi = 542, .dst_lo = 505, .step2 = true }, .{ .lo = 544, .hi = 544, .dst_lo = 414, .step2 = false }, .{ .lo = 546, .hi = 562, .dst_lo = 547, .step2 = true }, .{ .lo = 570, .hi = 570, .dst_lo = 11365, .step2 = false }, .{ .lo = 571, .hi = 571, .dst_lo = 572, .step2 = false }, .{ .lo = 573, .hi = 573, .dst_lo = 410, .step2 = false }, .{ .lo = 574, .hi = 574, .dst_lo = 11366, .step2 = false }, .{ .lo = 577, .hi = 577, .dst_lo = 578, .step2 = false }, .{ .lo = 579, .hi = 579, .dst_lo = 384, .step2 = false }, .{ .lo = 580, .hi = 580, .dst_lo = 649, .step2 = false }, .{ .lo = 581, .hi = 581, .dst_lo = 652, .step2 = false }, .{ .lo = 582, .hi = 590, .dst_lo = 583, .step2 = true }, .{ .lo = 880, .hi = 882, .dst_lo = 881, .step2 = true }, .{ .lo = 886, .hi = 886, .dst_lo = 887, .step2 = false }, .{ .lo = 895, .hi = 895, .dst_lo = 1011, .step2 = false }, .{ .lo = 902, .hi = 902, .dst_lo = 940, .step2 = false }, .{ .lo = 904, .hi = 906, .dst_lo = 941, .step2 = false }, .{ .lo = 908, .hi = 908, .dst_lo = 972, .step2 = false }, .{ .lo = 910, .hi = 911, .dst_lo = 973, .step2 = false }, .{ .lo = 913, .hi = 929, .dst_lo = 945, .step2 = false }, .{ .lo = 931, .hi = 939, .dst_lo = 963, .step2 = false }, .{ .lo = 975, .hi = 975, .dst_lo = 983, .step2 = false }, .{ .lo = 984, .hi = 1006, .dst_lo = 985, .step2 = true }, .{ .lo = 1012, .hi = 1012, .dst_lo = 952, .step2 = false }, .{ .lo = 1015, .hi = 1015, .dst_lo = 1016, .step2 = false }, .{ .lo = 1017, .hi = 1017, .dst_lo = 1010, .step2 = false }, .{ .lo = 1018, .hi = 1018, .dst_lo = 1019, .step2 = false }, .{ .lo = 1021, .hi = 1023, .dst_lo = 891, .step2 = false }, .{ .lo = 1024, .hi = 1039, .dst_lo = 1104, .step2 = false }, .{ .lo = 1040, .hi = 1071, .dst_lo = 1072, .step2 = false }, .{ .lo = 1120, .hi = 1152, .dst_lo = 1121, .step2 = true }, .{ .lo = 1162, .hi = 1214, .dst_lo = 1163, .step2 = true }, .{ .lo = 1216, .hi = 1216, .dst_lo = 1231, .step2 = false }, .{ .lo = 1217, .hi = 1229, .dst_lo = 1218, .step2 = true }, .{ .lo = 1232, .hi = 1326, .dst_lo = 1233, .step2 = true }, .{ .lo = 1329, .hi = 1366, .dst_lo = 1377, .step2 = false }, .{ .lo = 4256, .hi = 4293, .dst_lo = 11520, .step2 = false }, .{ .lo = 4295, .hi = 4295, .dst_lo = 11559, .step2 = false }, .{ .lo = 4301, .hi = 4301, .dst_lo = 11565, .step2 = false }, .{ .lo = 5024, .hi = 5103, .dst_lo = 43888, .step2 = false }, .{ .lo = 5104, .hi = 5109, .dst_lo = 5112, .step2 = false }, .{ .lo = 7312, .hi = 7354, .dst_lo = 4304, .step2 = false }, .{ .lo = 7357, .hi = 7359, .dst_lo = 4349, .step2 = false }, .{ .lo = 7680, .hi = 7828, .dst_lo = 7681, .step2 = true }, .{ .lo = 7838, .hi = 7838, .dst_lo = 223, .step2 = false }, .{ .lo = 7840, .hi = 7934, .dst_lo = 7841, .step2 = true }, .{ .lo = 7944, .hi = 7951, .dst_lo = 7936, .step2 = false }, .{ .lo = 7960, .hi = 7965, .dst_lo = 7952, .step2 = false }, .{ .lo = 7976, .hi = 7983, .dst_lo = 7968, .step2 = false }, .{ .lo = 7992, .hi = 7999, .dst_lo = 7984, .step2 = false }, .{ .lo = 8008, .hi = 8013, .dst_lo = 8000, .step2 = false }, .{ .lo = 8025, .hi = 8031, .dst_lo = 8017, .step2 = true }, .{ .lo = 8040, .hi = 8047, .dst_lo = 8032, .step2 = false }, .{ .lo = 8072, .hi = 8079, .dst_lo = 8064, .step2 = false }, .{ .lo = 8088, .hi = 8095, .dst_lo = 8080, .step2 = false }, .{ .lo = 8104, .hi = 8111, .dst_lo = 8096, .step2 = false }, .{ .lo = 8120, .hi = 8121, .dst_lo = 8112, .step2 = false }, .{ .lo = 8122, .hi = 8123, .dst_lo = 8048, .step2 = false }, .{ .lo = 8124, .hi = 8124, .dst_lo = 8115, .step2 = false }, .{ .lo = 8136, .hi = 8139, .dst_lo = 8050, .step2 = false }, .{ .lo = 8140, .hi = 8140, .dst_lo = 8131, .step2 = false }, .{ .lo = 8152, .hi = 8153, .dst_lo = 8144, .step2 = false }, .{ .lo = 8154, .hi = 8155, .dst_lo = 8054, .step2 = false }, .{ .lo = 8168, .hi = 8169, .dst_lo = 8160, .step2 = false }, .{ .lo = 8170, .hi = 8171, .dst_lo = 8058, .step2 = false }, .{ .lo = 8172, .hi = 8172, .dst_lo = 8165, .step2 = false }, .{ .lo = 8184, .hi = 8185, .dst_lo = 8056, .step2 = false }, .{ .lo = 8186, .hi = 8187, .dst_lo = 8060, .step2 = false }, .{ .lo = 8188, .hi = 8188, .dst_lo = 8179, .step2 = false }, .{ .lo = 8486, .hi = 8486, .dst_lo = 969, .step2 = false }, .{ .lo = 8490, .hi = 8490, .dst_lo = 107, .step2 = false }, .{ .lo = 8491, .hi = 8491, .dst_lo = 229, .step2 = false }, .{ .lo = 8498, .hi = 8498, .dst_lo = 8526, .step2 = false }, .{ .lo = 8544, .hi = 8559, .dst_lo = 8560, .step2 = false }, .{ .lo = 8579, .hi = 8579, .dst_lo = 8580, .step2 = false }, .{ .lo = 9398, .hi = 9423, .dst_lo = 9424, .step2 = false }, .{ .lo = 11264, .hi = 11311, .dst_lo = 11312, .step2 = false }, .{ .lo = 11360, .hi = 11360, .dst_lo = 11361, .step2 = false }, .{ .lo = 11362, .hi = 11362, .dst_lo = 619, .step2 = false }, .{ .lo = 11363, .hi = 11363, .dst_lo = 7549, .step2 = false }, .{ .lo = 11364, .hi = 11364, .dst_lo = 637, .step2 = false }, .{ .lo = 11367, .hi = 11371, .dst_lo = 11368, .step2 = true }, .{ .lo = 11373, .hi = 11373, .dst_lo = 593, .step2 = false }, .{ .lo = 11374, .hi = 11374, .dst_lo = 625, .step2 = false }, .{ .lo = 11375, .hi = 11375, .dst_lo = 592, .step2 = false }, .{ .lo = 11376, .hi = 11376, .dst_lo = 594, .step2 = false }, .{ .lo = 11378, .hi = 11378, .dst_lo = 11379, .step2 = false }, .{ .lo = 11381, .hi = 11381, .dst_lo = 11382, .step2 = false }, .{ .lo = 11390, .hi = 11391, .dst_lo = 575, .step2 = false }, .{ .lo = 11392, .hi = 11490, .dst_lo = 11393, .step2 = true }, .{ .lo = 11499, .hi = 11501, .dst_lo = 11500, .step2 = true }, .{ .lo = 11506, .hi = 11506, .dst_lo = 11507, .step2 = false }, .{ .lo = 42560, .hi = 42604, .dst_lo = 42561, .step2 = true }, .{ .lo = 42624, .hi = 42650, .dst_lo = 42625, .step2 = true }, .{ .lo = 42786, .hi = 42798, .dst_lo = 42787, .step2 = true }, .{ .lo = 42802, .hi = 42862, .dst_lo = 42803, .step2 = true }, .{ .lo = 42873, .hi = 42875, .dst_lo = 42874, .step2 = true }, .{ .lo = 42877, .hi = 42877, .dst_lo = 7545, .step2 = false }, .{ .lo = 42878, .hi = 42886, .dst_lo = 42879, .step2 = true }, .{ .lo = 42891, .hi = 42891, .dst_lo = 42892, .step2 = false }, .{ .lo = 42893, .hi = 42893, .dst_lo = 613, .step2 = false }, .{ .lo = 42896, .hi = 42898, .dst_lo = 42897, .step2 = true }, .{ .lo = 42902, .hi = 42920, .dst_lo = 42903, .step2 = true }, .{ .lo = 42922, .hi = 42922, .dst_lo = 614, .step2 = false }, .{ .lo = 42923, .hi = 42923, .dst_lo = 604, .step2 = false }, .{ .lo = 42924, .hi = 42924, .dst_lo = 609, .step2 = false }, .{ .lo = 42925, .hi = 42925, .dst_lo = 620, .step2 = false }, .{ .lo = 42926, .hi = 42926, .dst_lo = 618, .step2 = false }, .{ .lo = 42928, .hi = 42928, .dst_lo = 670, .step2 = false }, .{ .lo = 42929, .hi = 42929, .dst_lo = 647, .step2 = false }, .{ .lo = 42930, .hi = 42930, .dst_lo = 669, .step2 = false }, .{ .lo = 42931, .hi = 42931, .dst_lo = 43859, .step2 = false }, .{ .lo = 42932, .hi = 42946, .dst_lo = 42933, .step2 = true }, .{ .lo = 42948, .hi = 42948, .dst_lo = 42900, .step2 = false }, .{ .lo = 42949, .hi = 42949, .dst_lo = 642, .step2 = false }, .{ .lo = 42950, .hi = 42950, .dst_lo = 7566, .step2 = false }, .{ .lo = 42951, .hi = 42953, .dst_lo = 42952, .step2 = true }, .{ .lo = 42960, .hi = 42960, .dst_lo = 42961, .step2 = false }, .{ .lo = 42966, .hi = 42968, .dst_lo = 42967, .step2 = true }, .{ .lo = 42997, .hi = 42997, .dst_lo = 42998, .step2 = false }, .{ .lo = 65313, .hi = 65338, .dst_lo = 65345, .step2 = false }, .{ .lo = 66560, .hi = 66599, .dst_lo = 66600, .step2 = false }, .{ .lo = 66736, .hi = 66771, .dst_lo = 66776, .step2 = false }, .{ .lo = 66928, .hi = 66938, .dst_lo = 66967, .step2 = false }, .{ .lo = 66940, .hi = 66954, .dst_lo = 66979, .step2 = false }, .{ .lo = 66956, .hi = 66962, .dst_lo = 66995, .step2 = false }, .{ .lo = 66964, .hi = 66965, .dst_lo = 67003, .step2 = false }, .{ .lo = 68736, .hi = 68786, .dst_lo = 68800, .step2 = false }, .{ .lo = 71840, .hi = 71871, .dst_lo = 71872, .step2 = false }, .{ .lo = 93760, .hi = 93791, .dst_lo = 93792, .step2 = false }, .{ .lo = 125184, .hi = 125217, .dst_lo = 125218, .step2 = false } };
const alpha_ranges = [_]Range2{ .{ .lo = 65, .hi = 90 }, .{ .lo = 97, .hi = 122 }, .{ .lo = 170, .hi = 170 }, .{ .lo = 181, .hi = 181 }, .{ .lo = 186, .hi = 186 }, .{ .lo = 192, .hi = 214 }, .{ .lo = 216, .hi = 246 }, .{ .lo = 248, .hi = 705 }, .{ .lo = 710, .hi = 721 }, .{ .lo = 736, .hi = 740 }, .{ .lo = 748, .hi = 748 }, .{ .lo = 750, .hi = 750 }, .{ .lo = 880, .hi = 884 }, .{ .lo = 886, .hi = 887 }, .{ .lo = 890, .hi = 893 }, .{ .lo = 895, .hi = 895 }, .{ .lo = 902, .hi = 902 }, .{ .lo = 904, .hi = 906 }, .{ .lo = 908, .hi = 908 }, .{ .lo = 910, .hi = 929 }, .{ .lo = 931, .hi = 1013 }, .{ .lo = 1015, .hi = 1153 }, .{ .lo = 1162, .hi = 1327 }, .{ .lo = 1329, .hi = 1366 }, .{ .lo = 1369, .hi = 1369 }, .{ .lo = 1376, .hi = 1416 }, .{ .lo = 1488, .hi = 1514 }, .{ .lo = 1519, .hi = 1522 }, .{ .lo = 1568, .hi = 1610 }, .{ .lo = 1646, .hi = 1647 }, .{ .lo = 1649, .hi = 1747 }, .{ .lo = 1749, .hi = 1749 }, .{ .lo = 1765, .hi = 1766 }, .{ .lo = 1774, .hi = 1775 }, .{ .lo = 1786, .hi = 1788 }, .{ .lo = 1791, .hi = 1791 }, .{ .lo = 1808, .hi = 1808 }, .{ .lo = 1810, .hi = 1839 }, .{ .lo = 1869, .hi = 1957 }, .{ .lo = 1969, .hi = 1969 }, .{ .lo = 1994, .hi = 2026 }, .{ .lo = 2036, .hi = 2037 }, .{ .lo = 2042, .hi = 2042 }, .{ .lo = 2048, .hi = 2069 }, .{ .lo = 2074, .hi = 2074 }, .{ .lo = 2084, .hi = 2084 }, .{ .lo = 2088, .hi = 2088 }, .{ .lo = 2112, .hi = 2136 }, .{ .lo = 2144, .hi = 2154 }, .{ .lo = 2160, .hi = 2183 }, .{ .lo = 2185, .hi = 2190 }, .{ .lo = 2208, .hi = 2249 }, .{ .lo = 2308, .hi = 2361 }, .{ .lo = 2365, .hi = 2365 }, .{ .lo = 2384, .hi = 2384 }, .{ .lo = 2392, .hi = 2401 }, .{ .lo = 2417, .hi = 2432 }, .{ .lo = 2437, .hi = 2444 }, .{ .lo = 2447, .hi = 2448 }, .{ .lo = 2451, .hi = 2472 }, .{ .lo = 2474, .hi = 2480 }, .{ .lo = 2482, .hi = 2482 }, .{ .lo = 2486, .hi = 2489 }, .{ .lo = 2493, .hi = 2493 }, .{ .lo = 2510, .hi = 2510 }, .{ .lo = 2524, .hi = 2525 }, .{ .lo = 2527, .hi = 2529 }, .{ .lo = 2544, .hi = 2545 }, .{ .lo = 2556, .hi = 2556 }, .{ .lo = 2565, .hi = 2570 }, .{ .lo = 2575, .hi = 2576 }, .{ .lo = 2579, .hi = 2600 }, .{ .lo = 2602, .hi = 2608 }, .{ .lo = 2610, .hi = 2611 }, .{ .lo = 2613, .hi = 2614 }, .{ .lo = 2616, .hi = 2617 }, .{ .lo = 2649, .hi = 2652 }, .{ .lo = 2654, .hi = 2654 }, .{ .lo = 2674, .hi = 2676 }, .{ .lo = 2693, .hi = 2701 }, .{ .lo = 2703, .hi = 2705 }, .{ .lo = 2707, .hi = 2728 }, .{ .lo = 2730, .hi = 2736 }, .{ .lo = 2738, .hi = 2739 }, .{ .lo = 2741, .hi = 2745 }, .{ .lo = 2749, .hi = 2749 }, .{ .lo = 2768, .hi = 2768 }, .{ .lo = 2784, .hi = 2785 }, .{ .lo = 2809, .hi = 2809 }, .{ .lo = 2821, .hi = 2828 }, .{ .lo = 2831, .hi = 2832 }, .{ .lo = 2835, .hi = 2856 }, .{ .lo = 2858, .hi = 2864 }, .{ .lo = 2866, .hi = 2867 }, .{ .lo = 2869, .hi = 2873 }, .{ .lo = 2877, .hi = 2877 }, .{ .lo = 2908, .hi = 2909 }, .{ .lo = 2911, .hi = 2913 }, .{ .lo = 2929, .hi = 2929 }, .{ .lo = 2947, .hi = 2947 }, .{ .lo = 2949, .hi = 2954 }, .{ .lo = 2958, .hi = 2960 }, .{ .lo = 2962, .hi = 2965 }, .{ .lo = 2969, .hi = 2970 }, .{ .lo = 2972, .hi = 2972 }, .{ .lo = 2974, .hi = 2975 }, .{ .lo = 2979, .hi = 2980 }, .{ .lo = 2984, .hi = 2986 }, .{ .lo = 2990, .hi = 3001 }, .{ .lo = 3024, .hi = 3024 }, .{ .lo = 3077, .hi = 3084 }, .{ .lo = 3086, .hi = 3088 }, .{ .lo = 3090, .hi = 3112 }, .{ .lo = 3114, .hi = 3129 }, .{ .lo = 3133, .hi = 3133 }, .{ .lo = 3160, .hi = 3162 }, .{ .lo = 3165, .hi = 3165 }, .{ .lo = 3168, .hi = 3169 }, .{ .lo = 3200, .hi = 3200 }, .{ .lo = 3205, .hi = 3212 }, .{ .lo = 3214, .hi = 3216 }, .{ .lo = 3218, .hi = 3240 }, .{ .lo = 3242, .hi = 3251 }, .{ .lo = 3253, .hi = 3257 }, .{ .lo = 3261, .hi = 3261 }, .{ .lo = 3293, .hi = 3294 }, .{ .lo = 3296, .hi = 3297 }, .{ .lo = 3313, .hi = 3314 }, .{ .lo = 3332, .hi = 3340 }, .{ .lo = 3342, .hi = 3344 }, .{ .lo = 3346, .hi = 3386 }, .{ .lo = 3389, .hi = 3389 }, .{ .lo = 3406, .hi = 3406 }, .{ .lo = 3412, .hi = 3414 }, .{ .lo = 3423, .hi = 3425 }, .{ .lo = 3450, .hi = 3455 }, .{ .lo = 3461, .hi = 3478 }, .{ .lo = 3482, .hi = 3505 }, .{ .lo = 3507, .hi = 3515 }, .{ .lo = 3517, .hi = 3517 }, .{ .lo = 3520, .hi = 3526 }, .{ .lo = 3585, .hi = 3632 }, .{ .lo = 3634, .hi = 3635 }, .{ .lo = 3648, .hi = 3654 }, .{ .lo = 3713, .hi = 3714 }, .{ .lo = 3716, .hi = 3716 }, .{ .lo = 3718, .hi = 3722 }, .{ .lo = 3724, .hi = 3747 }, .{ .lo = 3749, .hi = 3749 }, .{ .lo = 3751, .hi = 3760 }, .{ .lo = 3762, .hi = 3763 }, .{ .lo = 3773, .hi = 3773 }, .{ .lo = 3776, .hi = 3780 }, .{ .lo = 3782, .hi = 3782 }, .{ .lo = 3804, .hi = 3807 }, .{ .lo = 3840, .hi = 3840 }, .{ .lo = 3904, .hi = 3911 }, .{ .lo = 3913, .hi = 3948 }, .{ .lo = 3976, .hi = 3980 }, .{ .lo = 4096, .hi = 4138 }, .{ .lo = 4159, .hi = 4159 }, .{ .lo = 4176, .hi = 4181 }, .{ .lo = 4186, .hi = 4189 }, .{ .lo = 4193, .hi = 4193 }, .{ .lo = 4197, .hi = 4198 }, .{ .lo = 4206, .hi = 4208 }, .{ .lo = 4213, .hi = 4225 }, .{ .lo = 4238, .hi = 4238 }, .{ .lo = 4256, .hi = 4293 }, .{ .lo = 4295, .hi = 4295 }, .{ .lo = 4301, .hi = 4301 }, .{ .lo = 4304, .hi = 4346 }, .{ .lo = 4348, .hi = 4680 }, .{ .lo = 4682, .hi = 4685 }, .{ .lo = 4688, .hi = 4694 }, .{ .lo = 4696, .hi = 4696 }, .{ .lo = 4698, .hi = 4701 }, .{ .lo = 4704, .hi = 4744 }, .{ .lo = 4746, .hi = 4749 }, .{ .lo = 4752, .hi = 4784 }, .{ .lo = 4786, .hi = 4789 }, .{ .lo = 4792, .hi = 4798 }, .{ .lo = 4800, .hi = 4800 }, .{ .lo = 4802, .hi = 4805 }, .{ .lo = 4808, .hi = 4822 }, .{ .lo = 4824, .hi = 4880 }, .{ .lo = 4882, .hi = 4885 }, .{ .lo = 4888, .hi = 4954 }, .{ .lo = 4992, .hi = 5007 }, .{ .lo = 5024, .hi = 5109 }, .{ .lo = 5112, .hi = 5117 }, .{ .lo = 5121, .hi = 5740 }, .{ .lo = 5743, .hi = 5759 }, .{ .lo = 5761, .hi = 5786 }, .{ .lo = 5792, .hi = 5866 }, .{ .lo = 5873, .hi = 5880 }, .{ .lo = 5888, .hi = 5905 }, .{ .lo = 5919, .hi = 5937 }, .{ .lo = 5952, .hi = 5969 }, .{ .lo = 5984, .hi = 5996 }, .{ .lo = 5998, .hi = 6000 }, .{ .lo = 6016, .hi = 6067 }, .{ .lo = 6103, .hi = 6103 }, .{ .lo = 6108, .hi = 6108 }, .{ .lo = 6176, .hi = 6264 }, .{ .lo = 6272, .hi = 6276 }, .{ .lo = 6279, .hi = 6312 }, .{ .lo = 6314, .hi = 6314 }, .{ .lo = 6320, .hi = 6389 }, .{ .lo = 6400, .hi = 6430 }, .{ .lo = 6480, .hi = 6509 }, .{ .lo = 6512, .hi = 6516 }, .{ .lo = 6528, .hi = 6571 }, .{ .lo = 6576, .hi = 6601 }, .{ .lo = 6656, .hi = 6678 }, .{ .lo = 6688, .hi = 6740 }, .{ .lo = 6823, .hi = 6823 }, .{ .lo = 6917, .hi = 6963 }, .{ .lo = 6981, .hi = 6988 }, .{ .lo = 7043, .hi = 7072 }, .{ .lo = 7086, .hi = 7087 }, .{ .lo = 7098, .hi = 7141 }, .{ .lo = 7168, .hi = 7203 }, .{ .lo = 7245, .hi = 7247 }, .{ .lo = 7258, .hi = 7293 }, .{ .lo = 7296, .hi = 7304 }, .{ .lo = 7312, .hi = 7354 }, .{ .lo = 7357, .hi = 7359 }, .{ .lo = 7401, .hi = 7404 }, .{ .lo = 7406, .hi = 7411 }, .{ .lo = 7413, .hi = 7414 }, .{ .lo = 7418, .hi = 7418 }, .{ .lo = 7424, .hi = 7615 }, .{ .lo = 7680, .hi = 7957 }, .{ .lo = 7960, .hi = 7965 }, .{ .lo = 7968, .hi = 8005 }, .{ .lo = 8008, .hi = 8013 }, .{ .lo = 8016, .hi = 8023 }, .{ .lo = 8025, .hi = 8025 }, .{ .lo = 8027, .hi = 8027 }, .{ .lo = 8029, .hi = 8029 }, .{ .lo = 8031, .hi = 8061 }, .{ .lo = 8064, .hi = 8116 }, .{ .lo = 8118, .hi = 8124 }, .{ .lo = 8126, .hi = 8126 }, .{ .lo = 8130, .hi = 8132 }, .{ .lo = 8134, .hi = 8140 }, .{ .lo = 8144, .hi = 8147 }, .{ .lo = 8150, .hi = 8155 }, .{ .lo = 8160, .hi = 8172 }, .{ .lo = 8178, .hi = 8180 }, .{ .lo = 8182, .hi = 8188 }, .{ .lo = 8305, .hi = 8305 }, .{ .lo = 8319, .hi = 8319 }, .{ .lo = 8336, .hi = 8348 }, .{ .lo = 8450, .hi = 8450 }, .{ .lo = 8455, .hi = 8455 }, .{ .lo = 8458, .hi = 8467 }, .{ .lo = 8469, .hi = 8469 }, .{ .lo = 8473, .hi = 8477 }, .{ .lo = 8484, .hi = 8484 }, .{ .lo = 8486, .hi = 8486 }, .{ .lo = 8488, .hi = 8488 }, .{ .lo = 8490, .hi = 8493 }, .{ .lo = 8495, .hi = 8505 }, .{ .lo = 8508, .hi = 8511 }, .{ .lo = 8517, .hi = 8521 }, .{ .lo = 8526, .hi = 8526 }, .{ .lo = 8579, .hi = 8580 }, .{ .lo = 11264, .hi = 11492 }, .{ .lo = 11499, .hi = 11502 }, .{ .lo = 11506, .hi = 11507 }, .{ .lo = 11520, .hi = 11557 }, .{ .lo = 11559, .hi = 11559 }, .{ .lo = 11565, .hi = 11565 }, .{ .lo = 11568, .hi = 11623 }, .{ .lo = 11631, .hi = 11631 }, .{ .lo = 11648, .hi = 11670 }, .{ .lo = 11680, .hi = 11686 }, .{ .lo = 11688, .hi = 11694 }, .{ .lo = 11696, .hi = 11702 }, .{ .lo = 11704, .hi = 11710 }, .{ .lo = 11712, .hi = 11718 }, .{ .lo = 11720, .hi = 11726 }, .{ .lo = 11728, .hi = 11734 }, .{ .lo = 11736, .hi = 11742 }, .{ .lo = 11823, .hi = 11823 }, .{ .lo = 12293, .hi = 12294 }, .{ .lo = 12337, .hi = 12341 }, .{ .lo = 12347, .hi = 12348 }, .{ .lo = 12353, .hi = 12438 }, .{ .lo = 12445, .hi = 12447 }, .{ .lo = 12449, .hi = 12538 }, .{ .lo = 12540, .hi = 12543 }, .{ .lo = 12549, .hi = 12591 }, .{ .lo = 12593, .hi = 12686 }, .{ .lo = 12704, .hi = 12735 }, .{ .lo = 12784, .hi = 12799 }, .{ .lo = 13312, .hi = 19903 }, .{ .lo = 19968, .hi = 42124 }, .{ .lo = 42192, .hi = 42237 }, .{ .lo = 42240, .hi = 42508 }, .{ .lo = 42512, .hi = 42527 }, .{ .lo = 42538, .hi = 42539 }, .{ .lo = 42560, .hi = 42606 }, .{ .lo = 42623, .hi = 42653 }, .{ .lo = 42656, .hi = 42725 }, .{ .lo = 42775, .hi = 42783 }, .{ .lo = 42786, .hi = 42888 }, .{ .lo = 42891, .hi = 42954 }, .{ .lo = 42960, .hi = 42961 }, .{ .lo = 42963, .hi = 42963 }, .{ .lo = 42965, .hi = 42969 }, .{ .lo = 42994, .hi = 43009 }, .{ .lo = 43011, .hi = 43013 }, .{ .lo = 43015, .hi = 43018 }, .{ .lo = 43020, .hi = 43042 }, .{ .lo = 43072, .hi = 43123 }, .{ .lo = 43138, .hi = 43187 }, .{ .lo = 43250, .hi = 43255 }, .{ .lo = 43259, .hi = 43259 }, .{ .lo = 43261, .hi = 43262 }, .{ .lo = 43274, .hi = 43301 }, .{ .lo = 43312, .hi = 43334 }, .{ .lo = 43360, .hi = 43388 }, .{ .lo = 43396, .hi = 43442 }, .{ .lo = 43471, .hi = 43471 }, .{ .lo = 43488, .hi = 43492 }, .{ .lo = 43494, .hi = 43503 }, .{ .lo = 43514, .hi = 43518 }, .{ .lo = 43520, .hi = 43560 }, .{ .lo = 43584, .hi = 43586 }, .{ .lo = 43588, .hi = 43595 }, .{ .lo = 43616, .hi = 43638 }, .{ .lo = 43642, .hi = 43642 }, .{ .lo = 43646, .hi = 43695 }, .{ .lo = 43697, .hi = 43697 }, .{ .lo = 43701, .hi = 43702 }, .{ .lo = 43705, .hi = 43709 }, .{ .lo = 43712, .hi = 43712 }, .{ .lo = 43714, .hi = 43714 }, .{ .lo = 43739, .hi = 43741 }, .{ .lo = 43744, .hi = 43754 }, .{ .lo = 43762, .hi = 43764 }, .{ .lo = 43777, .hi = 43782 }, .{ .lo = 43785, .hi = 43790 }, .{ .lo = 43793, .hi = 43798 }, .{ .lo = 43808, .hi = 43814 }, .{ .lo = 43816, .hi = 43822 }, .{ .lo = 43824, .hi = 43866 }, .{ .lo = 43868, .hi = 43881 }, .{ .lo = 43888, .hi = 44002 }, .{ .lo = 44032, .hi = 55203 }, .{ .lo = 55216, .hi = 55238 }, .{ .lo = 55243, .hi = 55291 }, .{ .lo = 63744, .hi = 64109 }, .{ .lo = 64112, .hi = 64217 }, .{ .lo = 64256, .hi = 64262 }, .{ .lo = 64275, .hi = 64279 }, .{ .lo = 64285, .hi = 64285 }, .{ .lo = 64287, .hi = 64296 }, .{ .lo = 64298, .hi = 64310 }, .{ .lo = 64312, .hi = 64316 }, .{ .lo = 64318, .hi = 64318 }, .{ .lo = 64320, .hi = 64321 }, .{ .lo = 64323, .hi = 64324 }, .{ .lo = 64326, .hi = 64433 }, .{ .lo = 64467, .hi = 64829 }, .{ .lo = 64848, .hi = 64911 }, .{ .lo = 64914, .hi = 64967 }, .{ .lo = 65008, .hi = 65019 }, .{ .lo = 65136, .hi = 65140 }, .{ .lo = 65142, .hi = 65276 }, .{ .lo = 65313, .hi = 65338 }, .{ .lo = 65345, .hi = 65370 }, .{ .lo = 65382, .hi = 65470 }, .{ .lo = 65474, .hi = 65479 }, .{ .lo = 65482, .hi = 65487 }, .{ .lo = 65490, .hi = 65495 }, .{ .lo = 65498, .hi = 65500 }, .{ .lo = 65536, .hi = 65547 }, .{ .lo = 65549, .hi = 65574 }, .{ .lo = 65576, .hi = 65594 }, .{ .lo = 65596, .hi = 65597 }, .{ .lo = 65599, .hi = 65613 }, .{ .lo = 65616, .hi = 65629 }, .{ .lo = 65664, .hi = 65786 }, .{ .lo = 66176, .hi = 66204 }, .{ .lo = 66208, .hi = 66256 }, .{ .lo = 66304, .hi = 66335 }, .{ .lo = 66349, .hi = 66368 }, .{ .lo = 66370, .hi = 66377 }, .{ .lo = 66384, .hi = 66421 }, .{ .lo = 66432, .hi = 66461 }, .{ .lo = 66464, .hi = 66499 }, .{ .lo = 66504, .hi = 66511 }, .{ .lo = 66560, .hi = 66717 }, .{ .lo = 66736, .hi = 66771 }, .{ .lo = 66776, .hi = 66811 }, .{ .lo = 66816, .hi = 66855 }, .{ .lo = 66864, .hi = 66915 }, .{ .lo = 66928, .hi = 66938 }, .{ .lo = 66940, .hi = 66954 }, .{ .lo = 66956, .hi = 66962 }, .{ .lo = 66964, .hi = 66965 }, .{ .lo = 66967, .hi = 66977 }, .{ .lo = 66979, .hi = 66993 }, .{ .lo = 66995, .hi = 67001 }, .{ .lo = 67003, .hi = 67004 }, .{ .lo = 67072, .hi = 67382 }, .{ .lo = 67392, .hi = 67413 }, .{ .lo = 67424, .hi = 67431 }, .{ .lo = 67456, .hi = 67461 }, .{ .lo = 67463, .hi = 67504 }, .{ .lo = 67506, .hi = 67514 }, .{ .lo = 67584, .hi = 67589 }, .{ .lo = 67592, .hi = 67592 }, .{ .lo = 67594, .hi = 67637 }, .{ .lo = 67639, .hi = 67640 }, .{ .lo = 67644, .hi = 67644 }, .{ .lo = 67647, .hi = 67669 }, .{ .lo = 67680, .hi = 67702 }, .{ .lo = 67712, .hi = 67742 }, .{ .lo = 67808, .hi = 67826 }, .{ .lo = 67828, .hi = 67829 }, .{ .lo = 67840, .hi = 67861 }, .{ .lo = 67872, .hi = 67897 }, .{ .lo = 67968, .hi = 68023 }, .{ .lo = 68030, .hi = 68031 }, .{ .lo = 68096, .hi = 68096 }, .{ .lo = 68112, .hi = 68115 }, .{ .lo = 68117, .hi = 68119 }, .{ .lo = 68121, .hi = 68149 }, .{ .lo = 68192, .hi = 68220 }, .{ .lo = 68224, .hi = 68252 }, .{ .lo = 68288, .hi = 68295 }, .{ .lo = 68297, .hi = 68324 }, .{ .lo = 68352, .hi = 68405 }, .{ .lo = 68416, .hi = 68437 }, .{ .lo = 68448, .hi = 68466 }, .{ .lo = 68480, .hi = 68497 }, .{ .lo = 68608, .hi = 68680 }, .{ .lo = 68736, .hi = 68786 }, .{ .lo = 68800, .hi = 68850 }, .{ .lo = 68864, .hi = 68899 }, .{ .lo = 69248, .hi = 69289 }, .{ .lo = 69296, .hi = 69297 }, .{ .lo = 69376, .hi = 69404 }, .{ .lo = 69415, .hi = 69415 }, .{ .lo = 69424, .hi = 69445 }, .{ .lo = 69488, .hi = 69505 }, .{ .lo = 69552, .hi = 69572 }, .{ .lo = 69600, .hi = 69622 }, .{ .lo = 69635, .hi = 69687 }, .{ .lo = 69745, .hi = 69746 }, .{ .lo = 69749, .hi = 69749 }, .{ .lo = 69763, .hi = 69807 }, .{ .lo = 69840, .hi = 69864 }, .{ .lo = 69891, .hi = 69926 }, .{ .lo = 69956, .hi = 69956 }, .{ .lo = 69959, .hi = 69959 }, .{ .lo = 69968, .hi = 70002 }, .{ .lo = 70006, .hi = 70006 }, .{ .lo = 70019, .hi = 70066 }, .{ .lo = 70081, .hi = 70084 }, .{ .lo = 70106, .hi = 70106 }, .{ .lo = 70108, .hi = 70108 }, .{ .lo = 70144, .hi = 70161 }, .{ .lo = 70163, .hi = 70187 }, .{ .lo = 70207, .hi = 70208 }, .{ .lo = 70272, .hi = 70278 }, .{ .lo = 70280, .hi = 70280 }, .{ .lo = 70282, .hi = 70285 }, .{ .lo = 70287, .hi = 70301 }, .{ .lo = 70303, .hi = 70312 }, .{ .lo = 70320, .hi = 70366 }, .{ .lo = 70405, .hi = 70412 }, .{ .lo = 70415, .hi = 70416 }, .{ .lo = 70419, .hi = 70440 }, .{ .lo = 70442, .hi = 70448 }, .{ .lo = 70450, .hi = 70451 }, .{ .lo = 70453, .hi = 70457 }, .{ .lo = 70461, .hi = 70461 }, .{ .lo = 70480, .hi = 70480 }, .{ .lo = 70493, .hi = 70497 }, .{ .lo = 70656, .hi = 70708 }, .{ .lo = 70727, .hi = 70730 }, .{ .lo = 70751, .hi = 70753 }, .{ .lo = 70784, .hi = 70831 }, .{ .lo = 70852, .hi = 70853 }, .{ .lo = 70855, .hi = 70855 }, .{ .lo = 71040, .hi = 71086 }, .{ .lo = 71128, .hi = 71131 }, .{ .lo = 71168, .hi = 71215 }, .{ .lo = 71236, .hi = 71236 }, .{ .lo = 71296, .hi = 71338 }, .{ .lo = 71352, .hi = 71352 }, .{ .lo = 71424, .hi = 71450 }, .{ .lo = 71488, .hi = 71494 }, .{ .lo = 71680, .hi = 71723 }, .{ .lo = 71840, .hi = 71903 }, .{ .lo = 71935, .hi = 71942 }, .{ .lo = 71945, .hi = 71945 }, .{ .lo = 71948, .hi = 71955 }, .{ .lo = 71957, .hi = 71958 }, .{ .lo = 71960, .hi = 71983 }, .{ .lo = 71999, .hi = 71999 }, .{ .lo = 72001, .hi = 72001 }, .{ .lo = 72096, .hi = 72103 }, .{ .lo = 72106, .hi = 72144 }, .{ .lo = 72161, .hi = 72161 }, .{ .lo = 72163, .hi = 72163 }, .{ .lo = 72192, .hi = 72192 }, .{ .lo = 72203, .hi = 72242 }, .{ .lo = 72250, .hi = 72250 }, .{ .lo = 72272, .hi = 72272 }, .{ .lo = 72284, .hi = 72329 }, .{ .lo = 72349, .hi = 72349 }, .{ .lo = 72368, .hi = 72440 }, .{ .lo = 72704, .hi = 72712 }, .{ .lo = 72714, .hi = 72750 }, .{ .lo = 72768, .hi = 72768 }, .{ .lo = 72818, .hi = 72847 }, .{ .lo = 72960, .hi = 72966 }, .{ .lo = 72968, .hi = 72969 }, .{ .lo = 72971, .hi = 73008 }, .{ .lo = 73030, .hi = 73030 }, .{ .lo = 73056, .hi = 73061 }, .{ .lo = 73063, .hi = 73064 }, .{ .lo = 73066, .hi = 73097 }, .{ .lo = 73112, .hi = 73112 }, .{ .lo = 73440, .hi = 73458 }, .{ .lo = 73474, .hi = 73474 }, .{ .lo = 73476, .hi = 73488 }, .{ .lo = 73490, .hi = 73523 }, .{ .lo = 73648, .hi = 73648 }, .{ .lo = 73728, .hi = 74649 }, .{ .lo = 74880, .hi = 75075 }, .{ .lo = 77712, .hi = 77808 }, .{ .lo = 77824, .hi = 78895 }, .{ .lo = 78913, .hi = 78918 }, .{ .lo = 82944, .hi = 83526 }, .{ .lo = 92160, .hi = 92728 }, .{ .lo = 92736, .hi = 92766 }, .{ .lo = 92784, .hi = 92862 }, .{ .lo = 92880, .hi = 92909 }, .{ .lo = 92928, .hi = 92975 }, .{ .lo = 92992, .hi = 92995 }, .{ .lo = 93027, .hi = 93047 }, .{ .lo = 93053, .hi = 93071 }, .{ .lo = 93760, .hi = 93823 }, .{ .lo = 93952, .hi = 94026 }, .{ .lo = 94032, .hi = 94032 }, .{ .lo = 94099, .hi = 94111 }, .{ .lo = 94176, .hi = 94177 }, .{ .lo = 94179, .hi = 94179 }, .{ .lo = 94208, .hi = 100343 }, .{ .lo = 100352, .hi = 101589 }, .{ .lo = 101632, .hi = 101640 }, .{ .lo = 110576, .hi = 110579 }, .{ .lo = 110581, .hi = 110587 }, .{ .lo = 110589, .hi = 110590 }, .{ .lo = 110592, .hi = 110882 }, .{ .lo = 110898, .hi = 110898 }, .{ .lo = 110928, .hi = 110930 }, .{ .lo = 110933, .hi = 110933 }, .{ .lo = 110948, .hi = 110951 }, .{ .lo = 110960, .hi = 111355 }, .{ .lo = 113664, .hi = 113770 }, .{ .lo = 113776, .hi = 113788 }, .{ .lo = 113792, .hi = 113800 }, .{ .lo = 113808, .hi = 113817 }, .{ .lo = 119808, .hi = 119892 }, .{ .lo = 119894, .hi = 119964 }, .{ .lo = 119966, .hi = 119967 }, .{ .lo = 119970, .hi = 119970 }, .{ .lo = 119973, .hi = 119974 }, .{ .lo = 119977, .hi = 119980 }, .{ .lo = 119982, .hi = 119993 }, .{ .lo = 119995, .hi = 119995 }, .{ .lo = 119997, .hi = 120003 }, .{ .lo = 120005, .hi = 120069 }, .{ .lo = 120071, .hi = 120074 }, .{ .lo = 120077, .hi = 120084 }, .{ .lo = 120086, .hi = 120092 }, .{ .lo = 120094, .hi = 120121 }, .{ .lo = 120123, .hi = 120126 }, .{ .lo = 120128, .hi = 120132 }, .{ .lo = 120134, .hi = 120134 }, .{ .lo = 120138, .hi = 120144 }, .{ .lo = 120146, .hi = 120485 }, .{ .lo = 120488, .hi = 120512 }, .{ .lo = 120514, .hi = 120538 }, .{ .lo = 120540, .hi = 120570 }, .{ .lo = 120572, .hi = 120596 }, .{ .lo = 120598, .hi = 120628 }, .{ .lo = 120630, .hi = 120654 }, .{ .lo = 120656, .hi = 120686 }, .{ .lo = 120688, .hi = 120712 }, .{ .lo = 120714, .hi = 120744 }, .{ .lo = 120746, .hi = 120770 }, .{ .lo = 120772, .hi = 120779 }, .{ .lo = 122624, .hi = 122654 }, .{ .lo = 122661, .hi = 122666 }, .{ .lo = 122928, .hi = 122989 }, .{ .lo = 123136, .hi = 123180 }, .{ .lo = 123191, .hi = 123197 }, .{ .lo = 123214, .hi = 123214 }, .{ .lo = 123536, .hi = 123565 }, .{ .lo = 123584, .hi = 123627 }, .{ .lo = 124112, .hi = 124139 }, .{ .lo = 124896, .hi = 124902 }, .{ .lo = 124904, .hi = 124907 }, .{ .lo = 124909, .hi = 124910 }, .{ .lo = 124912, .hi = 124926 }, .{ .lo = 124928, .hi = 125124 }, .{ .lo = 125184, .hi = 125251 }, .{ .lo = 125259, .hi = 125259 }, .{ .lo = 126464, .hi = 126467 }, .{ .lo = 126469, .hi = 126495 }, .{ .lo = 126497, .hi = 126498 }, .{ .lo = 126500, .hi = 126500 }, .{ .lo = 126503, .hi = 126503 }, .{ .lo = 126505, .hi = 126514 }, .{ .lo = 126516, .hi = 126519 }, .{ .lo = 126521, .hi = 126521 }, .{ .lo = 126523, .hi = 126523 }, .{ .lo = 126530, .hi = 126530 }, .{ .lo = 126535, .hi = 126535 }, .{ .lo = 126537, .hi = 126537 }, .{ .lo = 126539, .hi = 126539 }, .{ .lo = 126541, .hi = 126543 }, .{ .lo = 126545, .hi = 126546 }, .{ .lo = 126548, .hi = 126548 }, .{ .lo = 126551, .hi = 126551 }, .{ .lo = 126553, .hi = 126553 }, .{ .lo = 126555, .hi = 126555 }, .{ .lo = 126557, .hi = 126557 }, .{ .lo = 126559, .hi = 126559 }, .{ .lo = 126561, .hi = 126562 }, .{ .lo = 126564, .hi = 126564 }, .{ .lo = 126567, .hi = 126570 }, .{ .lo = 126572, .hi = 126578 }, .{ .lo = 126580, .hi = 126583 }, .{ .lo = 126585, .hi = 126588 }, .{ .lo = 126590, .hi = 126590 }, .{ .lo = 126592, .hi = 126601 }, .{ .lo = 126603, .hi = 126619 }, .{ .lo = 126625, .hi = 126627 }, .{ .lo = 126629, .hi = 126633 }, .{ .lo = 126635, .hi = 126651 }, .{ .lo = 131072, .hi = 173791 }, .{ .lo = 173824, .hi = 177977 }, .{ .lo = 177984, .hi = 178205 }, .{ .lo = 178208, .hi = 183969 }, .{ .lo = 183984, .hi = 191456 }, .{ .lo = 194560, .hi = 195101 }, .{ .lo = 196608, .hi = 201546 }, .{ .lo = 201552, .hi = 205743 } };
const cased_extra_ranges = [_]Range2{ .{ .lo = 5870, .hi = 5872 }, .{ .lo = 8544, .hi = 8578 }, .{ .lo = 8581, .hi = 8584 }, .{ .lo = 12295, .hi = 12295 }, .{ .lo = 12321, .hi = 12329 }, .{ .lo = 12344, .hi = 12346 }, .{ .lo = 42726, .hi = 42735 }, .{ .lo = 65856, .hi = 65908 }, .{ .lo = 66369, .hi = 66369 }, .{ .lo = 66378, .hi = 66378 }, .{ .lo = 66513, .hi = 66517 }, .{ .lo = 74752, .hi = 74862 } };
const ignorable_ranges = [_]Range2{ .{ .lo = 39, .hi = 39 }, .{ .lo = 46, .hi = 46 }, .{ .lo = 58, .hi = 58 }, .{ .lo = 94, .hi = 94 }, .{ .lo = 96, .hi = 96 }, .{ .lo = 168, .hi = 168 }, .{ .lo = 173, .hi = 173 }, .{ .lo = 175, .hi = 175 }, .{ .lo = 180, .hi = 180 }, .{ .lo = 183, .hi = 184 }, .{ .lo = 688, .hi = 879 }, .{ .lo = 884, .hi = 885 }, .{ .lo = 890, .hi = 890 }, .{ .lo = 900, .hi = 901 }, .{ .lo = 903, .hi = 903 }, .{ .lo = 1155, .hi = 1161 }, .{ .lo = 1369, .hi = 1369 }, .{ .lo = 1425, .hi = 1469 }, .{ .lo = 1471, .hi = 1471 }, .{ .lo = 1473, .hi = 1474 }, .{ .lo = 1476, .hi = 1477 }, .{ .lo = 1479, .hi = 1479 }, .{ .lo = 1536, .hi = 1541 }, .{ .lo = 1552, .hi = 1562 }, .{ .lo = 1564, .hi = 1564 }, .{ .lo = 1600, .hi = 1600 }, .{ .lo = 1611, .hi = 1631 }, .{ .lo = 1648, .hi = 1648 }, .{ .lo = 1750, .hi = 1757 }, .{ .lo = 1759, .hi = 1768 }, .{ .lo = 1770, .hi = 1773 }, .{ .lo = 1807, .hi = 1807 }, .{ .lo = 1809, .hi = 1809 }, .{ .lo = 1840, .hi = 1866 }, .{ .lo = 1958, .hi = 1968 }, .{ .lo = 2027, .hi = 2037 }, .{ .lo = 2042, .hi = 2042 }, .{ .lo = 2045, .hi = 2045 }, .{ .lo = 2070, .hi = 2093 }, .{ .lo = 2137, .hi = 2139 }, .{ .lo = 2184, .hi = 2184 }, .{ .lo = 2192, .hi = 2193 }, .{ .lo = 2200, .hi = 2207 }, .{ .lo = 2249, .hi = 2306 }, .{ .lo = 2362, .hi = 2362 }, .{ .lo = 2364, .hi = 2364 }, .{ .lo = 2369, .hi = 2376 }, .{ .lo = 2381, .hi = 2381 }, .{ .lo = 2385, .hi = 2391 }, .{ .lo = 2402, .hi = 2403 }, .{ .lo = 2417, .hi = 2417 }, .{ .lo = 2433, .hi = 2433 }, .{ .lo = 2492, .hi = 2492 }, .{ .lo = 2497, .hi = 2500 }, .{ .lo = 2509, .hi = 2509 }, .{ .lo = 2530, .hi = 2531 }, .{ .lo = 2558, .hi = 2558 }, .{ .lo = 2561, .hi = 2562 }, .{ .lo = 2620, .hi = 2620 }, .{ .lo = 2625, .hi = 2626 }, .{ .lo = 2631, .hi = 2632 }, .{ .lo = 2635, .hi = 2637 }, .{ .lo = 2641, .hi = 2641 }, .{ .lo = 2672, .hi = 2673 }, .{ .lo = 2677, .hi = 2677 }, .{ .lo = 2689, .hi = 2690 }, .{ .lo = 2748, .hi = 2748 }, .{ .lo = 2753, .hi = 2757 }, .{ .lo = 2759, .hi = 2760 }, .{ .lo = 2765, .hi = 2765 }, .{ .lo = 2786, .hi = 2787 }, .{ .lo = 2810, .hi = 2815 }, .{ .lo = 2817, .hi = 2817 }, .{ .lo = 2876, .hi = 2876 }, .{ .lo = 2879, .hi = 2879 }, .{ .lo = 2881, .hi = 2884 }, .{ .lo = 2893, .hi = 2893 }, .{ .lo = 2901, .hi = 2902 }, .{ .lo = 2914, .hi = 2915 }, .{ .lo = 2946, .hi = 2946 }, .{ .lo = 3008, .hi = 3008 }, .{ .lo = 3021, .hi = 3021 }, .{ .lo = 3072, .hi = 3072 }, .{ .lo = 3076, .hi = 3076 }, .{ .lo = 3132, .hi = 3132 }, .{ .lo = 3134, .hi = 3136 }, .{ .lo = 3142, .hi = 3144 }, .{ .lo = 3146, .hi = 3149 }, .{ .lo = 3157, .hi = 3158 }, .{ .lo = 3170, .hi = 3171 }, .{ .lo = 3201, .hi = 3201 }, .{ .lo = 3260, .hi = 3260 }, .{ .lo = 3263, .hi = 3263 }, .{ .lo = 3270, .hi = 3270 }, .{ .lo = 3276, .hi = 3277 }, .{ .lo = 3298, .hi = 3299 }, .{ .lo = 3328, .hi = 3329 }, .{ .lo = 3387, .hi = 3388 }, .{ .lo = 3393, .hi = 3396 }, .{ .lo = 3405, .hi = 3405 }, .{ .lo = 3426, .hi = 3427 }, .{ .lo = 3457, .hi = 3457 }, .{ .lo = 3530, .hi = 3530 }, .{ .lo = 3538, .hi = 3540 }, .{ .lo = 3542, .hi = 3542 }, .{ .lo = 3633, .hi = 3633 }, .{ .lo = 3636, .hi = 3642 }, .{ .lo = 3654, .hi = 3662 }, .{ .lo = 3761, .hi = 3761 }, .{ .lo = 3764, .hi = 3772 }, .{ .lo = 3782, .hi = 3782 }, .{ .lo = 3784, .hi = 3790 }, .{ .lo = 3864, .hi = 3865 }, .{ .lo = 3893, .hi = 3893 }, .{ .lo = 3895, .hi = 3895 }, .{ .lo = 3897, .hi = 3897 }, .{ .lo = 3953, .hi = 3966 }, .{ .lo = 3968, .hi = 3972 }, .{ .lo = 3974, .hi = 3975 }, .{ .lo = 3981, .hi = 3991 }, .{ .lo = 3993, .hi = 4028 }, .{ .lo = 4038, .hi = 4038 }, .{ .lo = 4141, .hi = 4144 }, .{ .lo = 4146, .hi = 4151 }, .{ .lo = 4153, .hi = 4154 }, .{ .lo = 4157, .hi = 4158 }, .{ .lo = 4184, .hi = 4185 }, .{ .lo = 4190, .hi = 4192 }, .{ .lo = 4209, .hi = 4212 }, .{ .lo = 4226, .hi = 4226 }, .{ .lo = 4229, .hi = 4230 }, .{ .lo = 4237, .hi = 4237 }, .{ .lo = 4253, .hi = 4253 }, .{ .lo = 4348, .hi = 4348 }, .{ .lo = 4957, .hi = 4959 }, .{ .lo = 5906, .hi = 5908 }, .{ .lo = 5938, .hi = 5939 }, .{ .lo = 5970, .hi = 5971 }, .{ .lo = 6002, .hi = 6003 }, .{ .lo = 6068, .hi = 6069 }, .{ .lo = 6071, .hi = 6077 }, .{ .lo = 6086, .hi = 6086 }, .{ .lo = 6089, .hi = 6099 }, .{ .lo = 6103, .hi = 6103 }, .{ .lo = 6109, .hi = 6109 }, .{ .lo = 6155, .hi = 6159 }, .{ .lo = 6211, .hi = 6211 }, .{ .lo = 6277, .hi = 6278 }, .{ .lo = 6313, .hi = 6313 }, .{ .lo = 6432, .hi = 6434 }, .{ .lo = 6439, .hi = 6440 }, .{ .lo = 6450, .hi = 6450 }, .{ .lo = 6457, .hi = 6459 }, .{ .lo = 6679, .hi = 6680 }, .{ .lo = 6683, .hi = 6683 }, .{ .lo = 6742, .hi = 6742 }, .{ .lo = 6744, .hi = 6750 }, .{ .lo = 6752, .hi = 6752 }, .{ .lo = 6754, .hi = 6754 }, .{ .lo = 6757, .hi = 6764 }, .{ .lo = 6771, .hi = 6780 }, .{ .lo = 6783, .hi = 6783 }, .{ .lo = 6823, .hi = 6823 }, .{ .lo = 6832, .hi = 6862 }, .{ .lo = 6912, .hi = 6915 }, .{ .lo = 6964, .hi = 6964 }, .{ .lo = 6966, .hi = 6970 }, .{ .lo = 6972, .hi = 6972 }, .{ .lo = 6978, .hi = 6978 }, .{ .lo = 7019, .hi = 7027 }, .{ .lo = 7040, .hi = 7041 }, .{ .lo = 7074, .hi = 7077 }, .{ .lo = 7080, .hi = 7081 }, .{ .lo = 7083, .hi = 7085 }, .{ .lo = 7142, .hi = 7142 }, .{ .lo = 7144, .hi = 7145 }, .{ .lo = 7149, .hi = 7149 }, .{ .lo = 7151, .hi = 7153 }, .{ .lo = 7212, .hi = 7219 }, .{ .lo = 7222, .hi = 7223 }, .{ .lo = 7288, .hi = 7293 }, .{ .lo = 7376, .hi = 7378 }, .{ .lo = 7380, .hi = 7392 }, .{ .lo = 7394, .hi = 7400 }, .{ .lo = 7405, .hi = 7405 }, .{ .lo = 7412, .hi = 7412 }, .{ .lo = 7416, .hi = 7417 }, .{ .lo = 7468, .hi = 7530 }, .{ .lo = 7544, .hi = 7544 }, .{ .lo = 7579, .hi = 7679 }, .{ .lo = 8125, .hi = 8125 }, .{ .lo = 8127, .hi = 8129 }, .{ .lo = 8141, .hi = 8143 }, .{ .lo = 8157, .hi = 8159 }, .{ .lo = 8173, .hi = 8175 }, .{ .lo = 8189, .hi = 8190 }, .{ .lo = 8203, .hi = 8207 }, .{ .lo = 8216, .hi = 8217 }, .{ .lo = 8228, .hi = 8228 }, .{ .lo = 8231, .hi = 8231 }, .{ .lo = 8234, .hi = 8238 }, .{ .lo = 8288, .hi = 8292 }, .{ .lo = 8294, .hi = 8303 }, .{ .lo = 8305, .hi = 8305 }, .{ .lo = 8319, .hi = 8319 }, .{ .lo = 8336, .hi = 8348 }, .{ .lo = 8400, .hi = 8432 }, .{ .lo = 11388, .hi = 11389 }, .{ .lo = 11503, .hi = 11505 }, .{ .lo = 11631, .hi = 11631 }, .{ .lo = 11647, .hi = 11647 }, .{ .lo = 11744, .hi = 11775 }, .{ .lo = 11823, .hi = 11823 }, .{ .lo = 12293, .hi = 12293 }, .{ .lo = 12330, .hi = 12333 }, .{ .lo = 12337, .hi = 12341 }, .{ .lo = 12347, .hi = 12347 }, .{ .lo = 12441, .hi = 12446 }, .{ .lo = 12540, .hi = 12542 }, .{ .lo = 40981, .hi = 40981 }, .{ .lo = 42232, .hi = 42237 }, .{ .lo = 42508, .hi = 42508 }, .{ .lo = 42607, .hi = 42610 }, .{ .lo = 42612, .hi = 42621 }, .{ .lo = 42623, .hi = 42623 }, .{ .lo = 42652, .hi = 42655 }, .{ .lo = 42736, .hi = 42737 }, .{ .lo = 42752, .hi = 42785 }, .{ .lo = 42864, .hi = 42864 }, .{ .lo = 42888, .hi = 42890 }, .{ .lo = 42994, .hi = 42996 }, .{ .lo = 43000, .hi = 43001 }, .{ .lo = 43010, .hi = 43010 }, .{ .lo = 43014, .hi = 43014 }, .{ .lo = 43019, .hi = 43019 }, .{ .lo = 43045, .hi = 43046 }, .{ .lo = 43052, .hi = 43052 }, .{ .lo = 43204, .hi = 43205 }, .{ .lo = 43232, .hi = 43249 }, .{ .lo = 43263, .hi = 43263 }, .{ .lo = 43302, .hi = 43309 }, .{ .lo = 43335, .hi = 43345 }, .{ .lo = 43392, .hi = 43394 }, .{ .lo = 43443, .hi = 43443 }, .{ .lo = 43446, .hi = 43449 }, .{ .lo = 43452, .hi = 43453 }, .{ .lo = 43471, .hi = 43471 }, .{ .lo = 43493, .hi = 43494 }, .{ .lo = 43561, .hi = 43566 }, .{ .lo = 43569, .hi = 43570 }, .{ .lo = 43573, .hi = 43574 }, .{ .lo = 43587, .hi = 43587 }, .{ .lo = 43596, .hi = 43596 }, .{ .lo = 43632, .hi = 43632 }, .{ .lo = 43644, .hi = 43644 }, .{ .lo = 43696, .hi = 43696 }, .{ .lo = 43698, .hi = 43700 }, .{ .lo = 43703, .hi = 43704 }, .{ .lo = 43710, .hi = 43711 }, .{ .lo = 43713, .hi = 43713 }, .{ .lo = 43741, .hi = 43741 }, .{ .lo = 43756, .hi = 43757 }, .{ .lo = 43763, .hi = 43764 }, .{ .lo = 43766, .hi = 43766 }, .{ .lo = 43867, .hi = 43871 }, .{ .lo = 43881, .hi = 43883 }, .{ .lo = 44005, .hi = 44005 }, .{ .lo = 44008, .hi = 44008 }, .{ .lo = 44013, .hi = 44013 }, .{ .lo = 64286, .hi = 64286 }, .{ .lo = 64434, .hi = 64450 }, .{ .lo = 65024, .hi = 65039 }, .{ .lo = 65056, .hi = 65071 }, .{ .lo = 65106, .hi = 65106 }, .{ .lo = 65109, .hi = 65109 }, .{ .lo = 65279, .hi = 65279 }, .{ .lo = 65287, .hi = 65287 }, .{ .lo = 65294, .hi = 65294 }, .{ .lo = 65306, .hi = 65306 }, .{ .lo = 65342, .hi = 65342 }, .{ .lo = 65344, .hi = 65344 }, .{ .lo = 65392, .hi = 65392 }, .{ .lo = 65438, .hi = 65439 }, .{ .lo = 65507, .hi = 65507 }, .{ .lo = 65529, .hi = 65531 }, .{ .lo = 66045, .hi = 66045 }, .{ .lo = 66272, .hi = 66272 }, .{ .lo = 66422, .hi = 66426 }, .{ .lo = 67456, .hi = 67461 }, .{ .lo = 67463, .hi = 67504 }, .{ .lo = 67506, .hi = 67514 }, .{ .lo = 68097, .hi = 68099 }, .{ .lo = 68101, .hi = 68102 }, .{ .lo = 68108, .hi = 68111 }, .{ .lo = 68152, .hi = 68154 }, .{ .lo = 68159, .hi = 68159 }, .{ .lo = 68325, .hi = 68326 }, .{ .lo = 68900, .hi = 68903 }, .{ .lo = 69291, .hi = 69292 }, .{ .lo = 69373, .hi = 69375 }, .{ .lo = 69446, .hi = 69456 }, .{ .lo = 69506, .hi = 69509 }, .{ .lo = 69633, .hi = 69633 }, .{ .lo = 69688, .hi = 69702 }, .{ .lo = 69744, .hi = 69744 }, .{ .lo = 69747, .hi = 69748 }, .{ .lo = 69759, .hi = 69761 }, .{ .lo = 69811, .hi = 69814 }, .{ .lo = 69817, .hi = 69818 }, .{ .lo = 69821, .hi = 69821 }, .{ .lo = 69826, .hi = 69826 }, .{ .lo = 69837, .hi = 69837 }, .{ .lo = 69888, .hi = 69890 }, .{ .lo = 69927, .hi = 69931 }, .{ .lo = 69933, .hi = 69940 }, .{ .lo = 70003, .hi = 70003 }, .{ .lo = 70016, .hi = 70017 }, .{ .lo = 70070, .hi = 70078 }, .{ .lo = 70089, .hi = 70092 }, .{ .lo = 70095, .hi = 70095 }, .{ .lo = 70191, .hi = 70193 }, .{ .lo = 70196, .hi = 70196 }, .{ .lo = 70198, .hi = 70199 }, .{ .lo = 70206, .hi = 70206 }, .{ .lo = 70209, .hi = 70209 }, .{ .lo = 70367, .hi = 70367 }, .{ .lo = 70371, .hi = 70378 }, .{ .lo = 70400, .hi = 70401 }, .{ .lo = 70459, .hi = 70460 }, .{ .lo = 70464, .hi = 70464 }, .{ .lo = 70502, .hi = 70508 }, .{ .lo = 70512, .hi = 70516 }, .{ .lo = 70712, .hi = 70719 }, .{ .lo = 70722, .hi = 70724 }, .{ .lo = 70726, .hi = 70726 }, .{ .lo = 70750, .hi = 70750 }, .{ .lo = 70835, .hi = 70840 }, .{ .lo = 70842, .hi = 70842 }, .{ .lo = 70847, .hi = 70848 }, .{ .lo = 70850, .hi = 70851 }, .{ .lo = 71090, .hi = 71093 }, .{ .lo = 71100, .hi = 71101 }, .{ .lo = 71103, .hi = 71104 }, .{ .lo = 71132, .hi = 71133 }, .{ .lo = 71219, .hi = 71226 }, .{ .lo = 71229, .hi = 71229 }, .{ .lo = 71231, .hi = 71232 }, .{ .lo = 71339, .hi = 71339 }, .{ .lo = 71341, .hi = 71341 }, .{ .lo = 71344, .hi = 71349 }, .{ .lo = 71351, .hi = 71351 }, .{ .lo = 71453, .hi = 71455 }, .{ .lo = 71458, .hi = 71461 }, .{ .lo = 71463, .hi = 71467 }, .{ .lo = 71727, .hi = 71735 }, .{ .lo = 71737, .hi = 71738 }, .{ .lo = 71995, .hi = 71996 }, .{ .lo = 71998, .hi = 71998 }, .{ .lo = 72003, .hi = 72003 }, .{ .lo = 72148, .hi = 72151 }, .{ .lo = 72154, .hi = 72155 }, .{ .lo = 72160, .hi = 72160 }, .{ .lo = 72193, .hi = 72202 }, .{ .lo = 72243, .hi = 72248 }, .{ .lo = 72251, .hi = 72254 }, .{ .lo = 72263, .hi = 72263 }, .{ .lo = 72273, .hi = 72278 }, .{ .lo = 72281, .hi = 72283 }, .{ .lo = 72330, .hi = 72342 }, .{ .lo = 72344, .hi = 72345 }, .{ .lo = 72752, .hi = 72758 }, .{ .lo = 72760, .hi = 72765 }, .{ .lo = 72767, .hi = 72767 }, .{ .lo = 72850, .hi = 72871 }, .{ .lo = 72874, .hi = 72880 }, .{ .lo = 72882, .hi = 72883 }, .{ .lo = 72885, .hi = 72886 }, .{ .lo = 73009, .hi = 73014 }, .{ .lo = 73018, .hi = 73018 }, .{ .lo = 73020, .hi = 73021 }, .{ .lo = 73023, .hi = 73029 }, .{ .lo = 73031, .hi = 73031 }, .{ .lo = 73104, .hi = 73105 }, .{ .lo = 73109, .hi = 73109 }, .{ .lo = 73111, .hi = 73111 }, .{ .lo = 73459, .hi = 73460 }, .{ .lo = 73472, .hi = 73473 }, .{ .lo = 73526, .hi = 73530 }, .{ .lo = 73536, .hi = 73536 }, .{ .lo = 73538, .hi = 73538 }, .{ .lo = 78896, .hi = 78912 }, .{ .lo = 78919, .hi = 78933 }, .{ .lo = 92912, .hi = 92916 }, .{ .lo = 92976, .hi = 92982 }, .{ .lo = 92992, .hi = 92995 }, .{ .lo = 94031, .hi = 94031 }, .{ .lo = 94095, .hi = 94111 }, .{ .lo = 94176, .hi = 94177 }, .{ .lo = 94179, .hi = 94180 }, .{ .lo = 110576, .hi = 110579 }, .{ .lo = 110581, .hi = 110587 }, .{ .lo = 110589, .hi = 110590 }, .{ .lo = 113821, .hi = 113822 }, .{ .lo = 113824, .hi = 113827 }, .{ .lo = 118528, .hi = 118573 }, .{ .lo = 118576, .hi = 118598 }, .{ .lo = 119143, .hi = 119145 }, .{ .lo = 119155, .hi = 119170 }, .{ .lo = 119173, .hi = 119179 }, .{ .lo = 119210, .hi = 119213 }, .{ .lo = 119362, .hi = 119364 }, .{ .lo = 121344, .hi = 121398 }, .{ .lo = 121403, .hi = 121452 }, .{ .lo = 121461, .hi = 121461 }, .{ .lo = 121476, .hi = 121476 }, .{ .lo = 121499, .hi = 121503 }, .{ .lo = 121505, .hi = 121519 }, .{ .lo = 122880, .hi = 122886 }, .{ .lo = 122888, .hi = 122904 }, .{ .lo = 122907, .hi = 122913 }, .{ .lo = 122915, .hi = 122916 }, .{ .lo = 122918, .hi = 122922 }, .{ .lo = 122928, .hi = 122989 }, .{ .lo = 123023, .hi = 123023 }, .{ .lo = 123184, .hi = 123197 }, .{ .lo = 123566, .hi = 123566 }, .{ .lo = 123628, .hi = 123631 }, .{ .lo = 124139, .hi = 124143 }, .{ .lo = 125136, .hi = 125142 }, .{ .lo = 125252, .hi = 125259 }, .{ .lo = 127995, .hi = 127999 }, .{ .lo = 917505, .hi = 917505 }, .{ .lo = 917536, .hi = 917631 }, .{ .lo = 917760, .hi = 917999 } };
const expansion_bytes = [_]u8{ 0xce, 0x91, 0xcd, 0x82, 0xcd, 0x85, 0xce, 0x91, 0xcd, 0x82, 0xce, 0x99, 0xce, 0x97, 0xcd, 0x82, 0xcd, 0x85, 0xce, 0x97, 0xcd, 0x82, 0xce, 0x99, 0xce, 0x99, 0xcc, 0x88, 0xcc, 0x80, 0xce, 0x99, 0xcc, 0x88, 0xcc, 0x81, 0xce, 0x99, 0xcc, 0x88, 0xcd, 0x82, 0xce, 0xa5, 0xcc, 0x88, 0xcc, 0x80, 0xce, 0xa5, 0xcc, 0x88, 0xcc, 0x81, 0xce, 0xa5, 0xcc, 0x88, 0xcd, 0x82, 0xce, 0xa5, 0xcc, 0x93, 0xcc, 0x80, 0xce, 0xa5, 0xcc, 0x93, 0xcc, 0x81, 0xce, 0xa5, 0xcc, 0x93, 0xcd, 0x82, 0xce, 0xa9, 0xcd, 0x82, 0xcd, 0x85, 0xce, 0xa9, 0xcd, 0x82, 0xce, 0x99, 0xe1, 0xbc, 0x88, 0xce, 0x99, 0xe1, 0xbc, 0x89, 0xce, 0x99, 0xe1, 0xbc, 0x8a, 0xce, 0x99, 0xe1, 0xbc, 0x8b, 0xce, 0x99, 0xe1, 0xbc, 0x8c, 0xce, 0x99, 0xe1, 0xbc, 0x8d, 0xce, 0x99, 0xe1, 0xbc, 0x8e, 0xce, 0x99, 0xe1, 0xbc, 0x8f, 0xce, 0x99, 0xe1, 0xbc, 0xa8, 0xce, 0x99, 0xe1, 0xbc, 0xa9, 0xce, 0x99, 0xe1, 0xbc, 0xaa, 0xce, 0x99, 0xe1, 0xbc, 0xab, 0xce, 0x99, 0xe1, 0xbc, 0xac, 0xce, 0x99, 0xe1, 0xbc, 0xad, 0xce, 0x99, 0xe1, 0xbc, 0xae, 0xce, 0x99, 0xe1, 0xbc, 0xaf, 0xce, 0x99, 0xe1, 0xbd, 0xa8, 0xce, 0x99, 0xe1, 0xbd, 0xa9, 0xce, 0x99, 0xe1, 0xbd, 0xaa, 0xce, 0x99, 0xe1, 0xbd, 0xab, 0xce, 0x99, 0xe1, 0xbd, 0xac, 0xce, 0x99, 0xe1, 0xbd, 0xad, 0xce, 0x99, 0xe1, 0xbd, 0xae, 0xce, 0x99, 0xe1, 0xbd, 0xaf, 0xce, 0x99, 0xe1, 0xbe, 0xba, 0xcd, 0x85, 0xe1, 0xbe, 0xba, 0xce, 0x99, 0xe1, 0xbf, 0x8a, 0xcd, 0x85, 0xe1, 0xbf, 0x8a, 0xce, 0x99, 0xe1, 0xbf, 0xba, 0xcd, 0x85, 0xe1, 0xbf, 0xba, 0xce, 0x99, 0xce, 0x86, 0xcd, 0x85, 0xce, 0x86, 0xce, 0x99, 0xce, 0x89, 0xcd, 0x85, 0xce, 0x89, 0xce, 0x99, 0xce, 0x8f, 0xcd, 0x85, 0xce, 0x8f, 0xce, 0x99, 0xce, 0x91, 0xce, 0x99, 0xce, 0x97, 0xce, 0x99, 0xce, 0x99, 0xcd, 0x82, 0xce, 0xa1, 0xcc, 0x93, 0xce, 0xa5, 0xcd, 0x82, 0xce, 0xa9, 0xce, 0x99, 0xd4, 0xb5, 0xd5, 0x92, 0xd4, 0xb5, 0xd6, 0x82, 0xd5, 0x84, 0xd4, 0xb5, 0xd5, 0x84, 0xd4, 0xbb, 0xd5, 0x84, 0xd4, 0xbd, 0xd5, 0x84, 0xd5, 0x86, 0xd5, 0x84, 0xd5, 0xa5, 0xd5, 0x84, 0xd5, 0xab, 0xd5, 0x84, 0xd5, 0xad, 0xd5, 0x84, 0xd5, 0xb6, 0xd5, 0x8e, 0xd5, 0x86, 0xd5, 0x8e, 0xd5, 0xb6, 0x41, 0xca, 0xbe, 0x46, 0x46, 0x49, 0x46, 0x46, 0x4c, 0x46, 0x66, 0x69, 0x46, 0x66, 0x6c, 0x48, 0xcc, 0xb1, 0x4a, 0xcc, 0x8c, 0x54, 0xcc, 0x88, 0x57, 0xcc, 0x8a, 0x59, 0xcc, 0x8a, 0xca, 0xbc, 0x4e, 0x46, 0x69, 0x46, 0x6c, 0x53, 0x53, 0x53, 0x54, 0x53, 0x73, 0x53, 0x74 };
const upper_expansions = [_]Expansion{ .{ .cp = 223, .offset = 373, .len = 2 }, .{ .cp = 329, .offset = 366, .len = 3 }, .{ .cp = 496, .offset = 354, .len = 3 }, .{ .cp = 912, .offset = 30, .len = 6 }, .{ .cp = 944, .offset = 48, .len = 6 }, .{ .cp = 1415, .offset = 288, .len = 4 }, .{ .cp = 7830, .offset = 351, .len = 3 }, .{ .cp = 7831, .offset = 357, .len = 3 }, .{ .cp = 7832, .offset = 360, .len = 3 }, .{ .cp = 7833, .offset = 363, .len = 3 }, .{ .cp = 7834, .offset = 336, .len = 3 }, .{ .cp = 8016, .offset = 60, .len = 4 }, .{ .cp = 8018, .offset = 60, .len = 6 }, .{ .cp = 8020, .offset = 66, .len = 6 }, .{ .cp = 8022, .offset = 72, .len = 6 }, .{ .cp = 8064, .offset = 90, .len = 5 }, .{ .cp = 8065, .offset = 95, .len = 5 }, .{ .cp = 8066, .offset = 100, .len = 5 }, .{ .cp = 8067, .offset = 105, .len = 5 }, .{ .cp = 8068, .offset = 110, .len = 5 }, .{ .cp = 8069, .offset = 115, .len = 5 }, .{ .cp = 8070, .offset = 120, .len = 5 }, .{ .cp = 8071, .offset = 125, .len = 5 }, .{ .cp = 8072, .offset = 90, .len = 5 }, .{ .cp = 8073, .offset = 95, .len = 5 }, .{ .cp = 8074, .offset = 100, .len = 5 }, .{ .cp = 8075, .offset = 105, .len = 5 }, .{ .cp = 8076, .offset = 110, .len = 5 }, .{ .cp = 8077, .offset = 115, .len = 5 }, .{ .cp = 8078, .offset = 120, .len = 5 }, .{ .cp = 8079, .offset = 125, .len = 5 }, .{ .cp = 8080, .offset = 130, .len = 5 }, .{ .cp = 8081, .offset = 135, .len = 5 }, .{ .cp = 8082, .offset = 140, .len = 5 }, .{ .cp = 8083, .offset = 145, .len = 5 }, .{ .cp = 8084, .offset = 150, .len = 5 }, .{ .cp = 8085, .offset = 155, .len = 5 }, .{ .cp = 8086, .offset = 160, .len = 5 }, .{ .cp = 8087, .offset = 165, .len = 5 }, .{ .cp = 8088, .offset = 130, .len = 5 }, .{ .cp = 8089, .offset = 135, .len = 5 }, .{ .cp = 8090, .offset = 140, .len = 5 }, .{ .cp = 8091, .offset = 145, .len = 5 }, .{ .cp = 8092, .offset = 150, .len = 5 }, .{ .cp = 8093, .offset = 155, .len = 5 }, .{ .cp = 8094, .offset = 160, .len = 5 }, .{ .cp = 8095, .offset = 165, .len = 5 }, .{ .cp = 8096, .offset = 170, .len = 5 }, .{ .cp = 8097, .offset = 175, .len = 5 }, .{ .cp = 8098, .offset = 180, .len = 5 }, .{ .cp = 8099, .offset = 185, .len = 5 }, .{ .cp = 8100, .offset = 190, .len = 5 }, .{ .cp = 8101, .offset = 195, .len = 5 }, .{ .cp = 8102, .offset = 200, .len = 5 }, .{ .cp = 8103, .offset = 205, .len = 5 }, .{ .cp = 8104, .offset = 170, .len = 5 }, .{ .cp = 8105, .offset = 175, .len = 5 }, .{ .cp = 8106, .offset = 180, .len = 5 }, .{ .cp = 8107, .offset = 185, .len = 5 }, .{ .cp = 8108, .offset = 190, .len = 5 }, .{ .cp = 8109, .offset = 195, .len = 5 }, .{ .cp = 8110, .offset = 200, .len = 5 }, .{ .cp = 8111, .offset = 205, .len = 5 }, .{ .cp = 8114, .offset = 215, .len = 5 }, .{ .cp = 8115, .offset = 264, .len = 4 }, .{ .cp = 8116, .offset = 244, .len = 4 }, .{ .cp = 8118, .offset = 0, .len = 4 }, .{ .cp = 8119, .offset = 6, .len = 6 }, .{ .cp = 8124, .offset = 264, .len = 4 }, .{ .cp = 8130, .offset = 225, .len = 5 }, .{ .cp = 8131, .offset = 268, .len = 4 }, .{ .cp = 8132, .offset = 252, .len = 4 }, .{ .cp = 8134, .offset = 12, .len = 4 }, .{ .cp = 8135, .offset = 18, .len = 6 }, .{ .cp = 8140, .offset = 268, .len = 4 }, .{ .cp = 8146, .offset = 24, .len = 6 }, .{ .cp = 8147, .offset = 30, .len = 6 }, .{ .cp = 8150, .offset = 272, .len = 4 }, .{ .cp = 8151, .offset = 36, .len = 6 }, .{ .cp = 8162, .offset = 42, .len = 6 }, .{ .cp = 8163, .offset = 48, .len = 6 }, .{ .cp = 8164, .offset = 276, .len = 4 }, .{ .cp = 8166, .offset = 280, .len = 4 }, .{ .cp = 8167, .offset = 54, .len = 6 }, .{ .cp = 8178, .offset = 235, .len = 5 }, .{ .cp = 8179, .offset = 284, .len = 4 }, .{ .cp = 8180, .offset = 260, .len = 4 }, .{ .cp = 8182, .offset = 78, .len = 4 }, .{ .cp = 8183, .offset = 84, .len = 6 }, .{ .cp = 8188, .offset = 284, .len = 4 }, .{ .cp = 64256, .offset = 339, .len = 2 }, .{ .cp = 64257, .offset = 340, .len = 2 }, .{ .cp = 64258, .offset = 343, .len = 2 }, .{ .cp = 64259, .offset = 339, .len = 3 }, .{ .cp = 64260, .offset = 342, .len = 3 }, .{ .cp = 64261, .offset = 375, .len = 2 }, .{ .cp = 64262, .offset = 375, .len = 2 }, .{ .cp = 64275, .offset = 308, .len = 4 }, .{ .cp = 64276, .offset = 296, .len = 4 }, .{ .cp = 64277, .offset = 300, .len = 4 }, .{ .cp = 64278, .offset = 328, .len = 4 }, .{ .cp = 64279, .offset = 304, .len = 4 } };
const title_expansions = [_]Expansion{ .{ .cp = 223, .offset = 377, .len = 2 }, .{ .cp = 329, .offset = 366, .len = 3 }, .{ .cp = 496, .offset = 354, .len = 3 }, .{ .cp = 912, .offset = 30, .len = 6 }, .{ .cp = 944, .offset = 48, .len = 6 }, .{ .cp = 1415, .offset = 292, .len = 4 }, .{ .cp = 7830, .offset = 351, .len = 3 }, .{ .cp = 7831, .offset = 357, .len = 3 }, .{ .cp = 7832, .offset = 360, .len = 3 }, .{ .cp = 7833, .offset = 363, .len = 3 }, .{ .cp = 7834, .offset = 336, .len = 3 }, .{ .cp = 8016, .offset = 60, .len = 4 }, .{ .cp = 8018, .offset = 60, .len = 6 }, .{ .cp = 8020, .offset = 66, .len = 6 }, .{ .cp = 8022, .offset = 72, .len = 6 }, .{ .cp = 8114, .offset = 210, .len = 5 }, .{ .cp = 8116, .offset = 240, .len = 4 }, .{ .cp = 8118, .offset = 0, .len = 4 }, .{ .cp = 8119, .offset = 0, .len = 6 }, .{ .cp = 8130, .offset = 220, .len = 5 }, .{ .cp = 8132, .offset = 248, .len = 4 }, .{ .cp = 8134, .offset = 12, .len = 4 }, .{ .cp = 8135, .offset = 12, .len = 6 }, .{ .cp = 8146, .offset = 24, .len = 6 }, .{ .cp = 8147, .offset = 30, .len = 6 }, .{ .cp = 8150, .offset = 272, .len = 4 }, .{ .cp = 8151, .offset = 36, .len = 6 }, .{ .cp = 8162, .offset = 42, .len = 6 }, .{ .cp = 8163, .offset = 48, .len = 6 }, .{ .cp = 8164, .offset = 276, .len = 4 }, .{ .cp = 8166, .offset = 280, .len = 4 }, .{ .cp = 8167, .offset = 54, .len = 6 }, .{ .cp = 8178, .offset = 230, .len = 5 }, .{ .cp = 8180, .offset = 256, .len = 4 }, .{ .cp = 8182, .offset = 78, .len = 4 }, .{ .cp = 8183, .offset = 78, .len = 6 }, .{ .cp = 64256, .offset = 345, .len = 2 }, .{ .cp = 64257, .offset = 369, .len = 2 }, .{ .cp = 64258, .offset = 371, .len = 2 }, .{ .cp = 64259, .offset = 345, .len = 3 }, .{ .cp = 64260, .offset = 348, .len = 3 }, .{ .cp = 64261, .offset = 379, .len = 2 }, .{ .cp = 64262, .offset = 379, .len = 2 }, .{ .cp = 64275, .offset = 324, .len = 4 }, .{ .cp = 64276, .offset = 312, .len = 4 }, .{ .cp = 64277, .offset = 316, .len = 4 }, .{ .cp = 64278, .offset = 332, .len = 4 }, .{ .cp = 64279, .offset = 320, .len = 4 } };

/// Index of the last entry whose `lo`/`cp` is <= `cp` (the only entry that
/// can contain `cp`, tables being sorted and non-overlapping), or `null`
/// when `cp` precedes the first entry. `std.sort.lowerBound` computes the
/// midpoint without overflow.
fn rangeCandidate(table: anytype, cp: u21) ?usize {
    const T = @TypeOf(table[0]);
    const S = struct {
        fn cmp(ctx: u21, item: T) std.math.Order {
            const key: u21 = if (@hasField(T, "lo")) item.lo else item.cp;
            return std.math.order(ctx, key);
        }
    };
    const succ = std.sort.lowerBound(T, table, cp, S.cmp);
    // Exact hit: the successor is the entry itself (expansions, index 0).
    if (succ < table.len) {
        const key: u21 = if (@hasField(T, "lo")) table[succ].lo else table[succ].cp;
        if (key == cp) return succ;
    }
    if (succ == 0) return null;
    return succ - 1;
}

fn mapSimple(table: []const CaseRange, cp: u21) ?u21 {
    const i = rangeCandidate(table, cp) orelse return null;
    const r = table[i];
    if (cp > r.hi) return null;
    if (r.step2 and ((cp - r.lo) & 1) != 0) return null;
    return r.dst_lo + (cp - r.lo);
}

fn findExpansion(table: []const Expansion, cp: u21) ?[]const u8 {
    const i = rangeCandidate(table, cp) orelse return null;
    const e = table[i];
    if (e.cp != cp) return null;
    return expansion_bytes[e.offset..][0..e.len];
}

fn inRanges(table: []const Range2, cp: u21) bool {
    const i = rangeCandidate(table, cp) orelse return false;
    return cp <= table[i].hi;
}

/// True for cased characters in sigma-final context scans (L* and Nl).
fn isCased(cp: u21) bool {
    return inRanges(&alpha_ranges, cp) or inRanges(&cased_extra_ranges, cp);
}

/// Titlecase exceptions relative to `upper_simple` (returns `cp` when
/// `title_simple` leaves `cp` unchanged despite an `upper_simple` entry).
fn titleOverride(cp: u21) ?u21 {
    return switch (cp) {
        0x01C4, 0x01C6 => 0x01C5,
        0x01C7, 0x01C9 => 0x01C8,
        0x01CA, 0x01CC => 0x01CB,
        0x01F1, 0x01F3 => 0x01F2,
        0x01C5, 0x01C8, 0x01CB, 0x01F2 => cp,
        0x10D0...0x10FA, 0x10FD...0x10FF => cp,
        0x1F80...0x1F87, 0x1F90...0x1F97, 0x1FA0...0x1FA7 => cp + 8,
        0x1FB3 => 0x1FBC,
        0x1FC3 => 0x1FCC,
        0x1FF3 => 0x1FFC,
        else => null,
    };
}

fn isIgnorable(cp: u21) bool {
    return inRanges(&ignorable_ranges, cp);
}

/// Decodes the code point at `offset`, or null when the bytes there are not
/// valid UTF-8 (callers copy such bytes through unchanged).
fn decodeAt(text: []const u8, offset: usize) ?struct { cp: u21, len: usize } {
    const b0 = text[offset];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(b0) catch return null;
    if (offset + len > text.len) return null;
    const cp = std.unicode.utf8Decode(text[offset..][0..len]) catch return null;
    return .{ .cp = cp, .len = len };
}

fn prevCodepoint(text: []const u8, before: usize) ?struct { cp: u21, start: usize } {
    if (before == 0) return null;
    const last = text[before - 1];
    if (last < 0x80) return .{ .cp = last, .start = before - 1 };
    var start = before - 1;
    while (start > 0 and (text[start] & 0xC0) == 0x80) start -= 1;
    const decoded = decodeAt(text, start) orelse return null;
    if (start + decoded.len != before) return null;
    return .{ .cp = decoded.cp, .start = start };
}

/// U+03A3 maps to U+03C2 (final) only when preceded (skipping ignorables) by
/// a cased character and not followed (skipping ignorables) by one.
fn isFinalSigma(text: []const u8, at: usize) bool {
    var i = at;
    var preceded = false;
    while (prevCodepoint(text, i)) |prev| {
        i = prev.start;
        if (isIgnorable(prev.cp)) continue;
        preceded = isCased(prev.cp);
        break;
    }
    if (!preceded) return false;
    var j = at + 2; // U+03A3 is two UTF-8 bytes.
    while (j < text.len) {
        const decoded = decodeAt(text, j) orelse return true;
        j += decoded.len;
        if (isIgnorable(decoded.cp)) continue;
        return !isCased(decoded.cp);
    }
    return true;
}

const Mode = enum { upper, lower, title, capitalize };
const CaseMode = enum { upper, lower, title };

fn mapCodepoint(text: []const u8, at: usize, cp: u21, raw: []const u8, mode: CaseMode, enc_buf: *[4]u8) []const u8 {
    if (cp < 0x80) {
        const b: u8 = @intCast(cp);
        switch (mode) {
            .upper, .title => if (b >= 'a' and b <= 'z') {
                enc_buf[0] = b - 32;
                return enc_buf[0..1];
            } else return raw,
            .lower => if (b >= 'A' and b <= 'Z') {
                enc_buf[0] = b + 32;
                return enc_buf[0..1];
            } else return raw,
        }
    }
    const simple: []const CaseRange = switch (mode) {
        .upper => blk: {
            if (findExpansion(&upper_expansions, cp)) |exp| return exp;
            break :blk &upper_simple;
        },
        .title => blk: {
            if (findExpansion(&title_expansions, cp)) |exp| return exp;
            if (titleOverride(cp)) |mapped| {
                if (mapped == cp) return raw;
                const n = std.unicode.utf8Encode(mapped, enc_buf) catch unreachable;
                return enc_buf[0..n];
            }
            break :blk &upper_simple;
        },
        .lower => blk: {
            if (cp == 0x0130) return "i\u{307}";
            if (cp == 0x03A3) {
                const n = std.unicode.utf8Encode(if (isFinalSigma(text, at)) 0x03C2 else 0x03C3, enc_buf) catch unreachable;
                return enc_buf[0..n];
            }
            break :blk &lower_simple;
        },
    };
    if (mapSimple(simple, cp)) |mapped| {
        const n = std.unicode.utf8Encode(mapped, enc_buf) catch unreachable;
        return enc_buf[0..n];
    }
    return raw;
}

fn appendMapped(list: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8, mode: Mode) std.mem.Allocator.Error!void {
    try list.ensureUnusedCapacity(alloc, text.len);
    var i: usize = 0;
    if (mode == .lower) {
        while (i < text.len and text[i] < 0x80) : (i += 1) {
            const b = text[i];
            list.appendAssumeCapacity(if (b >= 'A' and b <= 'Z') b + 32 else b);
        }
        if (i == text.len) return;
    } else if (mode == .upper) {
        while (i < text.len and text[i] < 0x80) : (i += 1) {
            const b = text[i];
            list.appendAssumeCapacity(if (b >= 'a' and b <= 'z') b - 32 else b);
        }
        if (i == text.len) return;
    }
    var at_start = true;
    var enc_buf: [4]u8 = undefined;
    while (i < text.len) {
        const decoded = decodeAt(text, i) orelse {
            try list.append(alloc, text[i]);
            i += 1;
            at_start = false;
            continue;
        };
        const at = i;
        const cp = decoded.cp;
        i += decoded.len;
        const raw = text[at..i];
        const case_mode: CaseMode = switch (mode) {
            .upper => .upper,
            .lower => .lower,
            .title => if (at_start) .title else .lower,
            .capitalize => if (at == 0) .title else .lower,
        };
        try list.appendSlice(alloc, mapCodepoint(text, at, cp, raw, case_mode, &enc_buf));
        if (mode == .title) {
            // Python `str.isalpha` (category L*) drives titlecase word starts.
            at_start = if (cp < 0x80) !std.ascii.isAlphabetic(@intCast(cp)) else !inRanges(&alpha_ranges, cp);
        }
    }
}

fn mapAlloc(alloc: std.mem.Allocator, text: []const u8, mode: Mode) std.mem.Allocator.Error![]u8 {
    var list: std.ArrayList(u8) = try .initCapacity(alloc, text.len);
    errdefer list.deinit(alloc);
    try appendMapped(&list, alloc, text, mode);
    return list.toOwnedSlice(alloc);
}

/// Python `str.upper()` over UTF-8 text; invalid bytes pass through.
pub fn upper(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    return mapAlloc(alloc, text, .upper);
}

/// Python `str.lower()` over UTF-8 text; invalid bytes pass through.
pub fn lower(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    return mapAlloc(alloc, text, .lower);
}

/// Python `str.title()` over UTF-8 text; invalid bytes pass through.
/// A code point is titlecased when the previous one is not a letter.
pub fn title(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    return mapAlloc(alloc, text, .title);
}

/// Python `str.capitalize()`: first code point titlecased, the rest lowered.
pub fn capitalize(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    return mapAlloc(alloc, text, .capitalize);
}

/// Allocation-free check whether `text` matches lowercase ASCII `token` under
/// Python `str.lower()` or `str.upper()` (handles e.g. long-s, ff ligature,
/// Kelvin sign). Invalid bytes never match.
pub fn eqlFoldToken(text: []const u8, token: []const u8) bool {
    var has_non_ascii = false;
    var match = text.len == token.len;
    for (text, 0..) |b, i| {
        if (b >= 0x80) {
            has_non_ascii = true;
            break;
        }
        if (match) {
            const low = if (b >= 'A' and b <= 'Z') b + 32 else b;
            if (low != token[i]) match = false;
        }
    }
    if (!has_non_ascii) return match;
    return eqlFoldMode(text, token, .lower) or eqlFoldMode(text, token, .upper);
}

fn eqlFoldMode(text: []const u8, token: []const u8, mode: CaseMode) bool {
    var ti: usize = 0;
    var i: usize = 0;
    var enc_buf: [4]u8 = undefined;
    while (i < text.len) {
        const decoded = decodeAt(text, i) orelse return false;
        const raw = text[i..][0..decoded.len];
        const mapped = mapCodepoint(text, i, decoded.cp, raw, mode, &enc_buf);
        if (mapped.len > token.len - ti) return false;
        for (mapped, token[ti..][0..mapped.len]) |mb, tb| {
            const want: u8 = if (mode == .upper) std.ascii.toUpper(tb) else tb;
            if (mb != want) return false;
        }
        ti += mapped.len;
        i += decoded.len;
    }
    return ti == token.len;
}

/// Number of Unicode code points in `text`; invalid bytes each count once.
pub fn codepointCount(text: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const decoded = decodeAt(text, i) orelse {
            i += 1;
            count += 1;
            continue;
        };
        i += decoded.len;
        count += 1;
    }
    return count;
}

/// Byte length of the first code point, or 0 for empty input. Invalid lead
/// bytes count as one byte so slicing never drops data.
pub fn firstCodepointLen(text: []const u8) usize {
    if (text.len == 0) return 0;
    const decoded = decodeAt(text, 0) orelse return 1;
    return decoded.len;
}

/// Byte length of the last code point, or 0 for empty input.
pub fn lastCodepointLen(text: []const u8) usize {
    if (text.len == 0) return 0;
    const prev = prevCodepoint(text, text.len) orelse return 1;
    return text.len - prev.start;
}

/// True for code points Python `str.strip()`/`str.split()` (and `float()` /
/// `int()` parsing) treat as whitespace: the Unicode White_Space property
/// plus the C0 separators U+001C..U+001F (Python's `str.isspace` includes
/// them even though Unicode White_Space does not; `"\x1ctrue\x1c".strip()`
/// is "true"). U+FEFF is not whitespace in either.
pub fn isWhitespace(cp: u21) bool {
    return switch (cp) {
        0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x1C...0x1F, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// True for bidirectional formatting controls (bidi embeddings/overrides,
/// isolates, directional marks, and U+FEFF): invisible in terminal and UI
/// rendering, so they can spoof identity-bearing text (feed names, paths).
pub fn isBidiControl(cp: u21) bool {
    return switch (cp) {
        0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF => true,
        else => false,
    };
}

/// True for Unicode format control (Cf) code points shared across identity
/// validation checks (announcements feeds and authorization usernames).
pub fn isFormatControl(cp: u21) bool {
    return switch (cp) {
        0x00AD, // soft hyphen (format)
        0x0600...0x0605,
        0x06DD,
        0x070F,
        0x0890...0x0891,
        0x08E2,
        0x180E,
        0x200B...0x200F,
        0x202A...0x202E,
        0x2060...0x206F,
        0xFFF9...0xFFFB,
        0x110BD,
        0x110CD,
        0x13430...0x13438,
        0x1BCA0...0x1BCA3,
        0x1D173...0x1D182,
        0xE0001,
        0xE0020...0xE007F,
        => true,
        else => false,
    };
}

/// Python permits underscores only between decimal digits (int()/float(),
/// Nd digits included); std.fmt.parseInt otherwise accepts runs like "1__0".
pub fn validNumberSeparators(text: []const u8) bool {
    var prev_digit = false;
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b < 0x80) {
            if (b == '_') {
                if (!prev_digit) return false;
                if (i + 1 >= text.len) return false;
                const nb = text[i + 1];
                if (nb < 0x80) {
                    if (nb < '0' or nb > '9') return false;
                } else {
                    const nd = decodeAt(text, i + 1) orelse return false;
                    if (decimalDigit(nd.cp) == null) return false;
                }
                prev_digit = false;
            } else {
                prev_digit = b >= '0' and b <= '9';
            }
            i += 1;
            continue;
        }
        const d = decodeAt(text, i) orelse {
            prev_digit = false;
            i += 1;
            continue;
        };
        prev_digit = decimalDigit(d.cp) != null;
        i += d.len;
    }
    return true;
}

/// Code point at `offset` as `(cp, byte_len)`, or null when the bytes
/// there are not valid UTF-8 (invalid bytes are never whitespace/separators).
pub fn decodeCodepointAt(text: []const u8, offset: usize) ?struct { cp: u21, len: usize } {
    if (offset >= text.len) return null;
    const d = decodeAt(text, offset) orelse return null;
    return .{ .cp = d.cp, .len = d.len };
}

// Identifier tables (Unicode 15.0 categories Nd/Mn/Mc/Pc, matching the
// case tables above): Python `str.isidentifier` / Jinja NAME tokens.
const decimal_digit_ranges = [_]Range2{ .{ .lo = 48, .hi = 57 }, .{ .lo = 1632, .hi = 1641 }, .{ .lo = 1776, .hi = 1785 }, .{ .lo = 1984, .hi = 1993 }, .{ .lo = 2406, .hi = 2415 }, .{ .lo = 2534, .hi = 2543 }, .{ .lo = 2662, .hi = 2671 }, .{ .lo = 2790, .hi = 2799 }, .{ .lo = 2918, .hi = 2927 }, .{ .lo = 3046, .hi = 3055 }, .{ .lo = 3174, .hi = 3183 }, .{ .lo = 3302, .hi = 3311 }, .{ .lo = 3430, .hi = 3439 }, .{ .lo = 3558, .hi = 3567 }, .{ .lo = 3664, .hi = 3673 }, .{ .lo = 3792, .hi = 3801 }, .{ .lo = 3872, .hi = 3881 }, .{ .lo = 4160, .hi = 4169 }, .{ .lo = 4240, .hi = 4249 }, .{ .lo = 6112, .hi = 6121 }, .{ .lo = 6160, .hi = 6169 }, .{ .lo = 6470, .hi = 6479 }, .{ .lo = 6608, .hi = 6617 }, .{ .lo = 6784, .hi = 6793 }, .{ .lo = 6800, .hi = 6809 }, .{ .lo = 6992, .hi = 7001 }, .{ .lo = 7088, .hi = 7097 }, .{ .lo = 7232, .hi = 7241 }, .{ .lo = 7248, .hi = 7257 }, .{ .lo = 42528, .hi = 42537 }, .{ .lo = 43216, .hi = 43225 }, .{ .lo = 43264, .hi = 43273 }, .{ .lo = 43472, .hi = 43481 }, .{ .lo = 43504, .hi = 43513 }, .{ .lo = 43600, .hi = 43609 }, .{ .lo = 44016, .hi = 44025 }, .{ .lo = 65296, .hi = 65305 }, .{ .lo = 66720, .hi = 66729 }, .{ .lo = 68912, .hi = 68921 }, .{ .lo = 69734, .hi = 69743 }, .{ .lo = 69872, .hi = 69881 }, .{ .lo = 69942, .hi = 69951 }, .{ .lo = 70096, .hi = 70105 }, .{ .lo = 70384, .hi = 70393 }, .{ .lo = 70736, .hi = 70745 }, .{ .lo = 70864, .hi = 70873 }, .{ .lo = 71248, .hi = 71257 }, .{ .lo = 71360, .hi = 71369 }, .{ .lo = 71472, .hi = 71481 }, .{ .lo = 71904, .hi = 71913 }, .{ .lo = 72016, .hi = 72025 }, .{ .lo = 72784, .hi = 72793 }, .{ .lo = 73040, .hi = 73049 }, .{ .lo = 73120, .hi = 73129 }, .{ .lo = 73552, .hi = 73561 }, .{ .lo = 92768, .hi = 92777 }, .{ .lo = 92864, .hi = 92873 }, .{ .lo = 93008, .hi = 93017 }, .{ .lo = 120782, .hi = 120831 }, .{ .lo = 123200, .hi = 123209 }, .{ .lo = 123632, .hi = 123641 }, .{ .lo = 124144, .hi = 124153 }, .{ .lo = 125264, .hi = 125273 }, .{ .lo = 130032, .hi = 130041 } };
const mark_ranges = [_]Range2{ .{ .lo = 768, .hi = 879 }, .{ .lo = 1155, .hi = 1159 }, .{ .lo = 1425, .hi = 1469 }, .{ .lo = 1471, .hi = 1471 }, .{ .lo = 1473, .hi = 1474 }, .{ .lo = 1476, .hi = 1477 }, .{ .lo = 1479, .hi = 1479 }, .{ .lo = 1552, .hi = 1562 }, .{ .lo = 1611, .hi = 1631 }, .{ .lo = 1648, .hi = 1648 }, .{ .lo = 1750, .hi = 1756 }, .{ .lo = 1759, .hi = 1764 }, .{ .lo = 1767, .hi = 1768 }, .{ .lo = 1770, .hi = 1773 }, .{ .lo = 1809, .hi = 1809 }, .{ .lo = 1840, .hi = 1866 }, .{ .lo = 1958, .hi = 1968 }, .{ .lo = 2027, .hi = 2035 }, .{ .lo = 2045, .hi = 2045 }, .{ .lo = 2070, .hi = 2073 }, .{ .lo = 2075, .hi = 2083 }, .{ .lo = 2085, .hi = 2087 }, .{ .lo = 2089, .hi = 2093 }, .{ .lo = 2137, .hi = 2139 }, .{ .lo = 2200, .hi = 2207 }, .{ .lo = 2250, .hi = 2273 }, .{ .lo = 2275, .hi = 2307 }, .{ .lo = 2362, .hi = 2364 }, .{ .lo = 2366, .hi = 2383 }, .{ .lo = 2385, .hi = 2391 }, .{ .lo = 2402, .hi = 2403 }, .{ .lo = 2433, .hi = 2435 }, .{ .lo = 2492, .hi = 2492 }, .{ .lo = 2494, .hi = 2500 }, .{ .lo = 2503, .hi = 2504 }, .{ .lo = 2507, .hi = 2509 }, .{ .lo = 2519, .hi = 2519 }, .{ .lo = 2530, .hi = 2531 }, .{ .lo = 2558, .hi = 2558 }, .{ .lo = 2561, .hi = 2563 }, .{ .lo = 2620, .hi = 2620 }, .{ .lo = 2622, .hi = 2626 }, .{ .lo = 2631, .hi = 2632 }, .{ .lo = 2635, .hi = 2637 }, .{ .lo = 2641, .hi = 2641 }, .{ .lo = 2672, .hi = 2673 }, .{ .lo = 2677, .hi = 2677 }, .{ .lo = 2689, .hi = 2691 }, .{ .lo = 2748, .hi = 2748 }, .{ .lo = 2750, .hi = 2757 }, .{ .lo = 2759, .hi = 2761 }, .{ .lo = 2763, .hi = 2765 }, .{ .lo = 2786, .hi = 2787 }, .{ .lo = 2810, .hi = 2815 }, .{ .lo = 2817, .hi = 2819 }, .{ .lo = 2876, .hi = 2876 }, .{ .lo = 2878, .hi = 2884 }, .{ .lo = 2887, .hi = 2888 }, .{ .lo = 2891, .hi = 2893 }, .{ .lo = 2901, .hi = 2903 }, .{ .lo = 2914, .hi = 2915 }, .{ .lo = 2946, .hi = 2946 }, .{ .lo = 3006, .hi = 3010 }, .{ .lo = 3014, .hi = 3016 }, .{ .lo = 3018, .hi = 3021 }, .{ .lo = 3031, .hi = 3031 }, .{ .lo = 3072, .hi = 3076 }, .{ .lo = 3132, .hi = 3132 }, .{ .lo = 3134, .hi = 3140 }, .{ .lo = 3142, .hi = 3144 }, .{ .lo = 3146, .hi = 3149 }, .{ .lo = 3157, .hi = 3158 }, .{ .lo = 3170, .hi = 3171 }, .{ .lo = 3201, .hi = 3203 }, .{ .lo = 3260, .hi = 3260 }, .{ .lo = 3262, .hi = 3268 }, .{ .lo = 3270, .hi = 3272 }, .{ .lo = 3274, .hi = 3277 }, .{ .lo = 3285, .hi = 3286 }, .{ .lo = 3298, .hi = 3299 }, .{ .lo = 3315, .hi = 3315 }, .{ .lo = 3328, .hi = 3331 }, .{ .lo = 3387, .hi = 3388 }, .{ .lo = 3390, .hi = 3396 }, .{ .lo = 3398, .hi = 3400 }, .{ .lo = 3402, .hi = 3405 }, .{ .lo = 3415, .hi = 3415 }, .{ .lo = 3426, .hi = 3427 }, .{ .lo = 3457, .hi = 3459 }, .{ .lo = 3530, .hi = 3530 }, .{ .lo = 3535, .hi = 3540 }, .{ .lo = 3542, .hi = 3542 }, .{ .lo = 3544, .hi = 3551 }, .{ .lo = 3570, .hi = 3571 }, .{ .lo = 3633, .hi = 3633 }, .{ .lo = 3636, .hi = 3642 }, .{ .lo = 3655, .hi = 3662 }, .{ .lo = 3761, .hi = 3761 }, .{ .lo = 3764, .hi = 3772 }, .{ .lo = 3784, .hi = 3790 }, .{ .lo = 3864, .hi = 3865 }, .{ .lo = 3893, .hi = 3893 }, .{ .lo = 3895, .hi = 3895 }, .{ .lo = 3897, .hi = 3897 }, .{ .lo = 3902, .hi = 3903 }, .{ .lo = 3953, .hi = 3972 }, .{ .lo = 3974, .hi = 3975 }, .{ .lo = 3981, .hi = 3991 }, .{ .lo = 3993, .hi = 4028 }, .{ .lo = 4038, .hi = 4038 }, .{ .lo = 4139, .hi = 4158 }, .{ .lo = 4182, .hi = 4185 }, .{ .lo = 4190, .hi = 4192 }, .{ .lo = 4194, .hi = 4196 }, .{ .lo = 4199, .hi = 4205 }, .{ .lo = 4209, .hi = 4212 }, .{ .lo = 4226, .hi = 4237 }, .{ .lo = 4239, .hi = 4239 }, .{ .lo = 4250, .hi = 4253 }, .{ .lo = 4957, .hi = 4959 }, .{ .lo = 5906, .hi = 5909 }, .{ .lo = 5938, .hi = 5940 }, .{ .lo = 5970, .hi = 5971 }, .{ .lo = 6002, .hi = 6003 }, .{ .lo = 6068, .hi = 6099 }, .{ .lo = 6109, .hi = 6109 }, .{ .lo = 6155, .hi = 6157 }, .{ .lo = 6159, .hi = 6159 }, .{ .lo = 6277, .hi = 6278 }, .{ .lo = 6313, .hi = 6313 }, .{ .lo = 6432, .hi = 6443 }, .{ .lo = 6448, .hi = 6459 }, .{ .lo = 6679, .hi = 6683 }, .{ .lo = 6741, .hi = 6750 }, .{ .lo = 6752, .hi = 6780 }, .{ .lo = 6783, .hi = 6783 }, .{ .lo = 6832, .hi = 6845 }, .{ .lo = 6847, .hi = 6862 }, .{ .lo = 6912, .hi = 6916 }, .{ .lo = 6964, .hi = 6980 }, .{ .lo = 7019, .hi = 7027 }, .{ .lo = 7040, .hi = 7042 }, .{ .lo = 7073, .hi = 7085 }, .{ .lo = 7142, .hi = 7155 }, .{ .lo = 7204, .hi = 7223 }, .{ .lo = 7376, .hi = 7378 }, .{ .lo = 7380, .hi = 7400 }, .{ .lo = 7405, .hi = 7405 }, .{ .lo = 7412, .hi = 7412 }, .{ .lo = 7415, .hi = 7417 }, .{ .lo = 7616, .hi = 7679 }, .{ .lo = 8400, .hi = 8412 }, .{ .lo = 8417, .hi = 8417 }, .{ .lo = 8421, .hi = 8432 }, .{ .lo = 11503, .hi = 11505 }, .{ .lo = 11647, .hi = 11647 }, .{ .lo = 11744, .hi = 11775 }, .{ .lo = 12330, .hi = 12335 }, .{ .lo = 12441, .hi = 12442 }, .{ .lo = 42607, .hi = 42607 }, .{ .lo = 42612, .hi = 42621 }, .{ .lo = 42654, .hi = 42655 }, .{ .lo = 42736, .hi = 42737 }, .{ .lo = 43010, .hi = 43010 }, .{ .lo = 43014, .hi = 43014 }, .{ .lo = 43019, .hi = 43019 }, .{ .lo = 43043, .hi = 43047 }, .{ .lo = 43052, .hi = 43052 }, .{ .lo = 43136, .hi = 43137 }, .{ .lo = 43188, .hi = 43205 }, .{ .lo = 43232, .hi = 43249 }, .{ .lo = 43263, .hi = 43263 }, .{ .lo = 43302, .hi = 43309 }, .{ .lo = 43335, .hi = 43347 }, .{ .lo = 43392, .hi = 43395 }, .{ .lo = 43443, .hi = 43456 }, .{ .lo = 43493, .hi = 43493 }, .{ .lo = 43561, .hi = 43574 }, .{ .lo = 43587, .hi = 43587 }, .{ .lo = 43596, .hi = 43597 }, .{ .lo = 43643, .hi = 43645 }, .{ .lo = 43696, .hi = 43696 }, .{ .lo = 43698, .hi = 43700 }, .{ .lo = 43703, .hi = 43704 }, .{ .lo = 43710, .hi = 43711 }, .{ .lo = 43713, .hi = 43713 }, .{ .lo = 43755, .hi = 43759 }, .{ .lo = 43765, .hi = 43766 }, .{ .lo = 44003, .hi = 44010 }, .{ .lo = 44012, .hi = 44013 }, .{ .lo = 64286, .hi = 64286 }, .{ .lo = 65024, .hi = 65039 }, .{ .lo = 65056, .hi = 65071 }, .{ .lo = 66045, .hi = 66045 }, .{ .lo = 66272, .hi = 66272 }, .{ .lo = 66422, .hi = 66426 }, .{ .lo = 68097, .hi = 68099 }, .{ .lo = 68101, .hi = 68102 }, .{ .lo = 68108, .hi = 68111 }, .{ .lo = 68152, .hi = 68154 }, .{ .lo = 68159, .hi = 68159 }, .{ .lo = 68325, .hi = 68326 }, .{ .lo = 68900, .hi = 68903 }, .{ .lo = 69291, .hi = 69292 }, .{ .lo = 69373, .hi = 69375 }, .{ .lo = 69446, .hi = 69456 }, .{ .lo = 69506, .hi = 69509 }, .{ .lo = 69632, .hi = 69634 }, .{ .lo = 69688, .hi = 69702 }, .{ .lo = 69744, .hi = 69744 }, .{ .lo = 69747, .hi = 69748 }, .{ .lo = 69759, .hi = 69762 }, .{ .lo = 69808, .hi = 69818 }, .{ .lo = 69826, .hi = 69826 }, .{ .lo = 69888, .hi = 69890 }, .{ .lo = 69927, .hi = 69940 }, .{ .lo = 69957, .hi = 69958 }, .{ .lo = 70003, .hi = 70003 }, .{ .lo = 70016, .hi = 70018 }, .{ .lo = 70067, .hi = 70080 }, .{ .lo = 70089, .hi = 70092 }, .{ .lo = 70094, .hi = 70095 }, .{ .lo = 70188, .hi = 70199 }, .{ .lo = 70206, .hi = 70206 }, .{ .lo = 70209, .hi = 70209 }, .{ .lo = 70367, .hi = 70378 }, .{ .lo = 70400, .hi = 70403 }, .{ .lo = 70459, .hi = 70460 }, .{ .lo = 70462, .hi = 70468 }, .{ .lo = 70471, .hi = 70472 }, .{ .lo = 70475, .hi = 70477 }, .{ .lo = 70487, .hi = 70487 }, .{ .lo = 70498, .hi = 70499 }, .{ .lo = 70502, .hi = 70508 }, .{ .lo = 70512, .hi = 70516 }, .{ .lo = 70709, .hi = 70726 }, .{ .lo = 70750, .hi = 70750 }, .{ .lo = 70832, .hi = 70851 }, .{ .lo = 71087, .hi = 71093 }, .{ .lo = 71096, .hi = 71104 }, .{ .lo = 71132, .hi = 71133 }, .{ .lo = 71216, .hi = 71232 }, .{ .lo = 71339, .hi = 71351 }, .{ .lo = 71453, .hi = 71467 }, .{ .lo = 71724, .hi = 71738 }, .{ .lo = 71984, .hi = 71989 }, .{ .lo = 71991, .hi = 71992 }, .{ .lo = 71995, .hi = 71998 }, .{ .lo = 72000, .hi = 72000 }, .{ .lo = 72002, .hi = 72003 }, .{ .lo = 72145, .hi = 72151 }, .{ .lo = 72154, .hi = 72160 }, .{ .lo = 72164, .hi = 72164 }, .{ .lo = 72193, .hi = 72202 }, .{ .lo = 72243, .hi = 72249 }, .{ .lo = 72251, .hi = 72254 }, .{ .lo = 72263, .hi = 72263 }, .{ .lo = 72273, .hi = 72283 }, .{ .lo = 72330, .hi = 72345 }, .{ .lo = 72751, .hi = 72758 }, .{ .lo = 72760, .hi = 72767 }, .{ .lo = 72850, .hi = 72871 }, .{ .lo = 72873, .hi = 72886 }, .{ .lo = 73009, .hi = 73014 }, .{ .lo = 73018, .hi = 73018 }, .{ .lo = 73020, .hi = 73021 }, .{ .lo = 73023, .hi = 73029 }, .{ .lo = 73031, .hi = 73031 }, .{ .lo = 73098, .hi = 73102 }, .{ .lo = 73104, .hi = 73105 }, .{ .lo = 73107, .hi = 73111 }, .{ .lo = 73459, .hi = 73462 }, .{ .lo = 73472, .hi = 73473 }, .{ .lo = 73475, .hi = 73475 }, .{ .lo = 73524, .hi = 73530 }, .{ .lo = 73534, .hi = 73538 }, .{ .lo = 78912, .hi = 78912 }, .{ .lo = 78919, .hi = 78933 }, .{ .lo = 92912, .hi = 92916 }, .{ .lo = 92976, .hi = 92982 }, .{ .lo = 94031, .hi = 94031 }, .{ .lo = 94033, .hi = 94087 }, .{ .lo = 94095, .hi = 94098 }, .{ .lo = 94180, .hi = 94180 }, .{ .lo = 94192, .hi = 94193 }, .{ .lo = 113821, .hi = 113822 }, .{ .lo = 118528, .hi = 118573 }, .{ .lo = 118576, .hi = 118598 }, .{ .lo = 119141, .hi = 119145 }, .{ .lo = 119149, .hi = 119154 }, .{ .lo = 119163, .hi = 119170 }, .{ .lo = 119173, .hi = 119179 }, .{ .lo = 119210, .hi = 119213 }, .{ .lo = 119362, .hi = 119364 }, .{ .lo = 121344, .hi = 121398 }, .{ .lo = 121403, .hi = 121452 }, .{ .lo = 121461, .hi = 121461 }, .{ .lo = 121476, .hi = 121476 }, .{ .lo = 121499, .hi = 121503 }, .{ .lo = 121505, .hi = 121519 }, .{ .lo = 122880, .hi = 122886 }, .{ .lo = 122888, .hi = 122904 }, .{ .lo = 122907, .hi = 122913 }, .{ .lo = 122915, .hi = 122916 }, .{ .lo = 122918, .hi = 122922 }, .{ .lo = 123023, .hi = 123023 }, .{ .lo = 123184, .hi = 123190 }, .{ .lo = 123566, .hi = 123566 }, .{ .lo = 123628, .hi = 123631 }, .{ .lo = 124140, .hi = 124143 }, .{ .lo = 125136, .hi = 125142 }, .{ .lo = 125252, .hi = 125258 }, .{ .lo = 917760, .hi = 917999 } };
const connector_punct_ranges = [_]Range2{ .{ .lo = 95, .hi = 95 }, .{ .lo = 8255, .hi = 8256 }, .{ .lo = 8276, .hi = 8276 }, .{ .lo = 65075, .hi = 65076 }, .{ .lo = 65101, .hi = 65103 }, .{ .lo = 65343, .hi = 65343 } };

/// True for `_` and every letter in `alpha_ranges`. Python's `str.isidentifier`
/// also accepts letter numbers such as U+2160, which the table leaves out.
pub fn isIdentifierStart(cp: u21) bool {
    if (cp < 0x80) return cp == '_' or std.ascii.isAlphabetic(@intCast(cp));
    return inRanges(&alpha_ranges, cp);
}

/// True for identifier-continue code points: identifier-start plus decimal
/// digits, marks, connector punctuation (Pc), and the two
/// Other_ID_Continue code points U+00B7/U+0387 (Python/XID continue set).
pub fn isIdentifierContinue(cp: u21) bool {
    if (cp < 0x80) return cp == '_' or std.ascii.isAlphanumeric(@intCast(cp));
    return inRanges(&alpha_ranges, cp) or inRanges(&decimal_digit_ranges, cp) or
        inRanges(&mark_ranges, cp) or inRanges(&connector_punct_ranges, cp) or
        cp == 0xB7 or cp == 0x387;
}

/// Drop leading code points satisfying `pred` (single-cp predicate).
pub fn trimStartWhere(text: []const u8, pred: *const fn (u21) bool) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const d = decodeAt(text, start) orelse break;
        if (!pred(d.cp)) break;
        start += d.len;
    }
    return text[start..];
}

/// First index whose code point satisfies `pred`, or `text.len`.
pub fn findWhere(text: []const u8, pred: *const fn (u21) bool) usize {
    var i: usize = 0;
    while (i < text.len) {
        const d = decodeAt(text, i) orelse return text.len;
        if (pred(d.cp)) return i;
        i += d.len;
    }
    return text.len;
}

fn isAsciiWhitespace(b: u8) bool {
    return switch (b) {
        ' ', '\t', '\n', '\r', 0x0B, 0x0C, 0x1C...0x1F => true,
        else => false,
    };
}

/// Trim Unicode whitespace (Python `str.strip()` units), so a NO-BREAK SPACE
/// or IDEOGRAPHIC SPACE around a value is not kept as part of it. Invalid
/// bytes are not whitespace and delimit the trim.
pub fn trim(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const b = text[start];
        if (b < 0x80) {
            if (!isAsciiWhitespace(b)) break;
            start += 1;
            continue;
        }
        const d = decodeAt(text, start) orelse break;
        if (!isWhitespace(d.cp)) break;
        start += d.len;
    }
    return trimEnd(text[start..]);
}

/// `trim` for the end of the text only.
pub fn trimEnd(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0) {
        const b = text[end - 1];
        if (b < 0x80) {
            if (!isAsciiWhitespace(b)) break;
            end -= 1;
            continue;
        }
        const prev = prevCodepoint(text, end) orelse break;
        if (!isWhitespace(prev.cp)) break;
        end = prev.start;
    }
    return text[0..end];
}

/// Longest valid UTF-8 prefix of `text` fitting in `max_bytes`, stopping before
/// any split multi-byte sequence or invalid interior byte.
pub fn truncateUtf8(text: []const u8, max_bytes: usize) []const u8 {
    const end = @min(text.len, max_bytes);
    var boundary: usize = 0;
    var i: usize = 0;
    while (i < end) {
        if (text[i] < 0x80) {
            i += 1;
            boundary = i;
            continue;
        }
        const decoded = decodeAt(text, i) orelse return text[0..i];
        i += decoded.len;
        if (i <= end) boundary = i;
    }
    return text[0..boundary];
}

/// Decimal digit value for Python `int()`/`float()` string parsing:
/// Unicode category Nd code points map to 0-9 by their position in a
/// ten-wide block (e.g. Arabic-Indic U+0660..U+0669, fullwidth
/// U+FF10..U+FF19). Non-Nd numerics (superscripts, fractions) are not
/// digits for these parsers and return null.
pub fn decimalDigit(cp: u21) ?u8 {
    if (cp < 0x80) return if (cp >= '0' and cp <= '9') @intCast(cp - '0') else null;
    if (cp < 0x660) return null;
    const blocks = [_]u21{
        0x660,   0x6F0,   0x7C0,   0x966,   0x9E6,   0xA66,   0xAE6,   0xB66,   0xBE6,   0xC66,
        0xCE6,   0xD66,   0xDE6,   0xE50,   0xED0,   0xF20,   0x1040,  0x1090,  0x17E0,  0x1810,
        0x1946,  0x19D0,  0x1A80,  0x1A90,  0x1B50,  0x1BB0,  0x1C40,  0x1C50,  0xA620,  0xA8D0,
        0xA900,  0xA9D0,  0xA9F0,  0xAA50,  0xABF0,  0xFF10,  0x104A0, 0x10D30, 0x11066, 0x110F0,
        0x11136, 0x111D0, 0x112F0, 0x11450, 0x114D0, 0x11650, 0x116C0, 0x11730, 0x118E0, 0x11950,
        0x11C50, 0x11D50, 0x11DA0, 0x11F50, 0x16A60, 0x16AC0, 0x16B50, 0x1D7CE, 0x1D7D8, 0x1D7E2,
        0x1D7F6, 0x1E140, 0x1E2F0, 0x1E4F0, 0x1E950, 0x1FBF0,
    };
    var lo: usize = 0;
    var hi: usize = blocks.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (blocks[mid] <= cp) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const base = blocks[lo - 1];
    return if (cp < base + 10) @intCast(cp - base) else null;
}

/// Normalize Python numeric string into `out` (`>= text.len`): maps Unicode
/// Nd digits to ASCII `'0'..'9'` and drops `_` (callers validate placement);
/// leaves ASCII `.`/`e`/signs. Returns null if already ASCII or containing
/// disallowed non-ASCII (caller falls back to original slice).
pub fn asciiDigits(text: []const u8, out: []u8) ?[]const u8 {
    var needs_work = false;
    for (text) |b| {
        if (b == '_' or b >= 0x80) {
            needs_work = true;
            break;
        }
    }
    if (!needs_work) return null;
    var written: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b < 0x80) {
            i += 1;
            if (b == '_') continue;
            out[written] = b;
            written += 1;
            continue;
        }
        const decoded = decodeAt(text, i) orelse return null;
        i += decoded.len;
        if (decimalDigit(decoded.cp)) |d| {
            out[written] = '0' + d;
            written += 1;
        } else return null;
    }
    return out[0..written];
}

test "unicode case mapping matches Python str operations" {
    const a = std.testing.allocator;
    var buf_storage: [256]u8 = undefined;
    _ = &buf_storage;
    try checkCase(a, "hello", "HELLO", "hello", "Hello", "Hello");
    try checkCase(a, "caf\u{e9}", "CAF\u{c9}", "caf\u{e9}", "Caf\u{e9}", "Caf\u{e9}");
    try checkCase(a, "\u{c9}LAN", "\u{c9}LAN", "\u{e9}lan", "\u{c9}lan", "\u{c9}lan");
    try checkCase(a, "stra\u{df}e", "STRASSE", "stra\u{df}e", "Stra\u{df}e", "Stra\u{df}e");
    try checkCase(a, "\u{3bf}\u{3a3}", "\u{39f}\u{3a3}", "\u{3bf}\u{3c2}", "\u{39f}\u{3c2}", "\u{39f}\u{3c2}");
    try checkCase(a, "\u{3a3}\u{3a3}", "\u{3a3}\u{3a3}", "\u{3c3}\u{3c2}", "\u{3a3}\u{3c2}", "\u{3a3}\u{3c2}");
    try checkCase(a, "\u{130}", "\u{130}", "i\u{307}", "\u{130}", "\u{130}");
    try checkCase(a, "\u{1f3}abc", "\u{1f1}ABC", "\u{1f3}abc", "\u{1f2}abc", "\u{1f2}abc");
    try checkCase(a, "they're", "THEY'RE", "they're", "They'Re", "They're");
    try checkCase(a, "\u{fb00}", "FF", "\u{fb00}", "Ff", "Ff");
    try checkCase(a, "\u{df}", "SS", "\u{df}", "Ss", "Ss");
    try checkCase(a, "a\xffb", "A\xffB", "a\xffb", "A\xffb", "A\xffb");
    try checkCase(a, "", "", "", "", "");
}

fn checkCase(alloc: std.mem.Allocator, input: []const u8, want_upper: []const u8, want_lower: []const u8, want_title: []const u8, want_capitalize: []const u8) !void {
    const up = try upper(alloc, input);
    defer alloc.free(up);
    try std.testing.expectEqualStrings(want_upper, up);
    const low = try lower(alloc, input);
    defer alloc.free(low);
    try std.testing.expectEqualStrings(want_lower, low);
    const tit = try title(alloc, input);
    defer alloc.free(tit);
    try std.testing.expectEqualStrings(want_title, tit);
    const cap = try capitalize(alloc, input);
    defer alloc.free(cap);
    try std.testing.expectEqualStrings(want_capitalize, cap);
}

test "eqlFoldToken matches Python-folded protocol tokens ASCII folding misses" {
    try std.testing.expect(eqlFoldToken("true", "true"));
    try std.testing.expect(eqlFoldToken("TRUE", "true"));
    try std.testing.expect(eqlFoldToken("fal\u{17f}e", "false")); // long s uppercases to S
    try std.testing.expect(eqlFoldToken("o\u{fb00}", "off")); // ff ligature uppercases to FF
    try std.testing.expect(eqlFoldToken("po\u{17f}t", "post"));
    try std.testing.expect(eqlFoldToken("bas\u{131}c", "basic")); // dotless i uppercases to I
    try std.testing.expect(eqlFoldToken("moonraker", "moonraker"));
    try std.testing.expect(eqlFoldToken("MOONRA\u{212a}ER", "moonraker")); // Kelvin sign lowers to k
    try std.testing.expect(!eqlFoldToken("tru\u{212a}", "true")); // folds to "truk", not a token
    try std.testing.expect(!eqlFoldToken("falsey", "false"));
    try std.testing.expect(!eqlFoldToken("fal\u{17f}ey", "false"));
    try std.testing.expect(!eqlFoldToken("", "false"));
    try std.testing.expect(!eqlFoldToken("a\xffb", "ab"));
}

test "codepoint helpers count and slice by code points" {
    try std.testing.expectEqual(@as(usize, 4), codepointCount("caf\u{e9}"));
    try std.testing.expectEqual(@as(usize, 5), codepointCount("caf\u{e9}\u{1f600}"));
    try std.testing.expectEqual(@as(usize, 0), codepointCount(""));
    try std.testing.expectEqual(@as(usize, 2), firstCodepointLen("\u{e9}x"));
    try std.testing.expectEqual(@as(usize, 4), lastCodepointLen("x\u{1f600}"));
    try std.testing.expectEqual(@as(usize, 0), firstCodepointLen(""));
    try std.testing.expectEqual(@as(usize, 0), lastCodepointLen(""));
    try std.testing.expectEqualStrings("aaa", truncateUtf8("aaa\u{20ac}bbb", 4));
    try std.testing.expectEqualStrings("aa", truncateUtf8("aa\u{20ac}", 3));
    try std.testing.expectEqualStrings("aaa\u{20ac}", truncateUtf8("aaa\u{20ac}b", 6));
    try std.testing.expectEqualStrings("aaa\u{20ac}bbb", truncateUtf8("aaa\u{20ac}bbb", 99));
    try std.testing.expectEqualStrings("", truncateUtf8("\u{20ac}", 2));
    // Invalid bytes inside the window are cut off, not kept in the prefix.
    try std.testing.expectEqualStrings("a", truncateUtf8("a\xffb", 2));
    try std.testing.expectEqualStrings("", truncateUtf8("\xff\xfeabc", 10));
    try std.testing.expectEqualStrings("ab", truncateUtf8("ab\xc3", 3));
    try std.testing.expectEqualStrings("ab", truncateUtf8("ab\x80cd", 99));
}

test "trim strips Unicode whitespace, not only ASCII" {
    try std.testing.expectEqualStrings("x", trim("\u{a0}x\u{a0}"));
    try std.testing.expectEqualStrings("x", trim("\u{2003}x\u{3000}"));
    try std.testing.expectEqualStrings("x", trim("\u{2028}x\u{2029}"));
    try std.testing.expectEqualStrings("\u{feff}x", trim("\u{feff}x"));
    try std.testing.expectEqualStrings("a b", trim("  a b\t"));
    try std.testing.expectEqualStrings("", trim("\u{85}\u{a0}"));
    try std.testing.expectEqualStrings("x\u{a0}y", trim("x\u{a0}y"));
    try std.testing.expectEqualStrings("\xffx", trim("\xffx"));
    try std.testing.expect(isWhitespace(0x0B));
    try std.testing.expect(!isWhitespace(0x200B)); // zero-width space is not Python whitespace
    // Python `str.strip()` also treats the C0 separators as whitespace.
    try std.testing.expect(isWhitespace(0x1C));
    try std.testing.expect(isWhitespace(0x1F));
    try std.testing.expectEqualStrings("x", trim("\u{1c}x\u{1f}"));
}

test "fuzz unicode case mapping never crashes on arbitrary bytes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var text: [128]u8 = undefined;
            smith.bytesWithHash(&text, 0);
            const a = std.testing.allocator;
            const up = try upper(a, &text);
            defer a.free(up);
            const low = try lower(a, &text);
            defer a.free(low);
            const tit = try title(a, &text);
            defer a.free(tit);
            const cap = try capitalize(a, &text);
            defer a.free(cap);
            _ = codepointCount(&text);
            _ = firstCodepointLen(&text);
            _ = lastCodepointLen(&text);
            const cut = truncateUtf8(&text, 17);
            try std.testing.expect(cut.len <= 17);
            try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
        }
    }.run, .{});
}

test "fuzz eqlFoldToken and asciiDigits: folded matches round-trip, spelling bounds hold" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var raw: [64]u8 = undefined;
            smith.bytesWithHash(&raw, 7);
            const text = raw[0..smith.slice(&raw)];
            for ([_][]const u8{ "true", "false", "on", "off", "toggle", "control", "post", "delete" }) |token| {
                if (eqlFoldToken(text, token)) {
                    // Match via either Python spelling: lower == token
                    // (Kelvin sign) or upper == token uppercased (long-s,
                    // ff ligature). Both cannot be asserted at once.
                    const low = try lower(std.testing.allocator, text);
                    defer std.testing.allocator.free(low);
                    const up = try upper(std.testing.allocator, text);
                    defer std.testing.allocator.free(up);
                    var upper_token: [16]u8 = undefined;
                    const want_up = std.ascii.upperString(&upper_token, token);
                    try std.testing.expect(std.mem.eql(u8, low, token) or std.mem.eql(u8, up, want_up));
                }
            }
            try std.testing.expect(eqlFoldToken(text, "") == (text.len == 0));
            var out: [64]u8 = undefined;
            if (asciiDigits(text, &out)) |spelling| {
                try std.testing.expect(spelling.len <= text.len);
                for (spelling) |b| try std.testing.expect((b >= '0' and b <= '9') or b == '+' or b == '-' or b == '.' or b == 'e' or b == 'E');
            } else {
                for (text) |b| try std.testing.expect(b < 0x80 and b != '_');
            }
            const trimmed = trim(text);
            try std.testing.expect(trimmed.len <= text.len);
            if (trimmed.len > 0) {
                try std.testing.expect(std.mem.startsWith(u8, text, trimmed) or std.mem.endsWith(u8, text, trimmed));
                try std.testing.expect(!isWhitespace(decodeCodepointAt(trimmed, 0).?.cp));
                const last_at = trimmed.len - lastCodepointLen(trimmed);
                try std.testing.expect(!isWhitespace(decodeCodepointAt(trimmed, last_at).?.cp));
            }
        }
    }.run, .{});
}
