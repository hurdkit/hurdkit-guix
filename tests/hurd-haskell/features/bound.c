/* Each native thread owns its slot, even while a safe call releases
   its capability. No thread may change another thread's slot. */
static _Thread_local int slot;

void rc_set_slot(int value)
{
    slot = value;
}

int rc_get_slot(void)
{
    return slot;
}
