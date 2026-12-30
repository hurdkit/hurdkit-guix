/* Observe the lifetime shared by multiple opens of the same object. */
static int value;

int rc_add(int n)
{
    value += n;
    return value;
}

int rc_read(int unused)
{
    (void)unused;
    return value;
}
