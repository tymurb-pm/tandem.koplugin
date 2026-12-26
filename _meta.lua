local _ = require("gettext")
return {
    -- Newer KOReader ignores the name; older versions need it to re-enable a disabled plugin.
    name = "tandem",
    fullname = _("Tandem"),
    description = _([[Your phone as a second screen: narration for Pacer, typing, pictures in colour, highlights, and sending books. Nothing to install on the phone.]]),
    version = "0.9.0",
}
