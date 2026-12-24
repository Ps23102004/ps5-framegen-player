import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
exit(Motion.selftest() ? 0 : 1)
