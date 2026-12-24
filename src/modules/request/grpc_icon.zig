const zigui = @import("zigui");

// The gRPC call-type icon, shared by the URL-bar badge and the sidebar/tab prefix badge. Bidi uses
// up-down: the icon set has no left-right arrow.
pub fn call_type_icon(client: bool, server: bool) zigui.Icon {
    if (client and server) return .chevron_up_down;
    if (server) return .arrow_down_to_line;
    if (client) return .arrow_up_to_line;
    return .arrow_right;
}
