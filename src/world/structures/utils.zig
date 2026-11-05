const std = @import("std");

/// Minimum vector length considered non-degenerate for normalization.
const min_length: f64 = 0.00001;

/// Unit vector along `v`. Returns `v` unchanged when its length is near zero.
pub inline fn vecNormalize(v: @Vector(3, f64)) @Vector(3, f64) {
    const len = @sqrt(@reduce(.Add, v * v));
    return if (len > min_length) v / @as(@Vector(3, f64), @splat(len)) else v;
}

pub inline fn dot(a: anytype, b: @TypeOf(a)) @typeInfo(@TypeOf(a)).vector.child {
    return @reduce(.Add, a * b);
}

test {
    std.testing.refAllDecls(@This());
}
