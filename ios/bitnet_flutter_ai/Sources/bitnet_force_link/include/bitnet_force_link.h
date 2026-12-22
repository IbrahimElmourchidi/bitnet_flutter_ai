// Swift Package Manager needs a public header in every C target. Nothing has
// to call this: see bitnet_force_link.m.
extern const void *bitnet_force_link_refs[];
