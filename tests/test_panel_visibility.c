#include "NT01PanelVisibility.h"
#include <assert.h>
#include <stdio.h>

int main(void)
{
    assert(!nt01_panel_visible(false, false, false, true, false, false));
    assert(nt01_panel_visible(false, false, true, true, false, false));
    assert(nt01_panel_visible(false, false, true, true, true, true));
    assert(!nt01_panel_visible(false, false, false, true, true, true));
    assert(nt01_panel_visible(false, false, false, true, true, false));
    assert(nt01_panel_visible(false, false, false, false, false, false));
    assert(!nt01_panel_visible(true, true, true, true, true, false));
    assert(nt01_panel_visible(true, false, false, true, false, false));
    assert(nt01_panel_manual_owner(502, 502) == 502);
    assert(nt01_panel_manual_owner(502, 520) == 0);
    assert(nt01_panel_manual_owner(502, 0) == 0);
    assert(nt01_panel_manual_owner(0, 0) == 0);
    puts("NT01 manual panel visibility: 12 assertions passed");
    return 0;
}
