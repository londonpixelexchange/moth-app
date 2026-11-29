// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

#include "MothSession.h"
#include <errno.h>
#include <stdlib.h>
#include <string.h>

int main(int argc,char **argv) {
    if (argc < 6 || strcmp(argv[1],"--session-broker")) return 2;
    char *end;
    errno=0;long rows=strtol(argv[3],&end,10);
    if (errno || *end || rows<2 || rows>1000) return 2;
    errno=0;long cols=strtol(argv[4],&end,10);
    if (errno || *end || cols<2 || cols>1000) return 2;
    return moth_session_broker(argv[2],(int)rows,(int)cols,argv[5],argv+5);
}
