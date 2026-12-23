/* ELF attribute fixture, never executed. */
void _start(void) {}
double abi_probe(double value) { return value; }
/* A relocated constant gives the linker something to place in GNU_RELRO. */
__attribute__((used, retain)) static void (*const relocated)(void) = _start;
