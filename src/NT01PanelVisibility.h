#ifndef NT01_PANEL_VISIBILITY_H
#define NT01_PANEL_VISIBILITY_H

#include <stdbool.h>
#include <stdint.h>

static inline int32_t nt01_panel_manual_owner(int32_t owner, int32_t foreground)
{
    return owner > 0 && owner == foreground ? owner : 0;
}

static inline bool nt01_panel_visible(bool pinned, bool manually_hidden, bool manual_show,
                                      bool trusted, bool editable, bool suppressed)
{
    if (pinned) return !manually_hidden;
    return manual_show || !trusted || (editable && !suppressed);
}

#endif
