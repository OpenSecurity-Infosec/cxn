//! Extensible ErrorHandler registry.
//!
//! Dispatches a classified error to the first registered handler whose
//! `supports` predicate accepts it. Additional error handlers (rate-limit
//! rerouting, tool-schema repair, or an external sidecar adapter) register here
//! without changing the transport middleware.

const std = @import("std");
const handler = @import("handler.zig");

pub const Registry = struct {
    handlers: []const handler.ErrorHandler,

    pub fn find(self: Registry, classification: *const handler.ErrorClassification) ?handler.ErrorHandler {
        for (self.handlers) |entry| {
            if (entry.supports(classification)) return entry;
        }
        return null;
    }

    pub fn dispatch(self: Registry, params: handler.HandleParams) !handler.HandleOutcome {
        const chosen = self.find(params.classification) orelse return .{ .passthrough = null };
        return chosen.handle(params);
    }
};

test "Registry dispatches to matching ErrorHandler and passes through unmatched categories" {
    const FakeHandler = struct {
        fn supports(_: ?*anyopaque, cls: *const handler.ErrorClassification) bool {
            return cls.category == .safety_refusal;
        }
        fn handle(_: ?*anyopaque, _: handler.HandleParams) anyerror!handler.HandleOutcome {
            return .cancelled;
        }
    };
    const handlers = [_]handler.ErrorHandler{.{
        .id = "fake_refusal",
        .category = .safety_refusal,
        .supports_fn = FakeHandler.supports,
        .handle_fn = FakeHandler.handle,
    }};
    const reg = Registry{ .handlers = &handlers };

    const refusal_cls = handler.ErrorClassification{ .category = .safety_refusal, .is_safety_refusal = true };
    const other_cls = handler.ErrorClassification{ .category = .unknown };
    try std.testing.expect(reg.find(&refusal_cls) != null);
    try std.testing.expectEqualStrings("fake_refusal", reg.find(&refusal_cls).?.id);
    try std.testing.expect(reg.find(&other_cls) == null);
}
