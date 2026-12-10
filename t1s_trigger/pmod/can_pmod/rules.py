"""Board rules for can_pmod: 2 layers, 1.6 mm, JLCPCB's standard 2-layer process (0.127 mm track/space and 0.3 mm
drill are its limits; this board stays at 0.2 mm space, 0.25 mm tracks and 0.6 / 0.3 mm vias)."""
RULES = {"min_clearance": 0.2, "min_connection": 0.0, "min_copper_edge_clearance": 0.3, "min_hole_clearance": 0.25,
         "min_hole_to_hole": 0.25, "min_microvia_diameter": 0.2, "min_microvia_drill": 0.1, "min_resolved_spokes": 1,
         "min_silk_clearance": 0.0, "min_text_height": 0.6, "min_text_thickness": 0.08, "min_through_hole_diameter": 0.3,
         "min_track_width": 0.2, "min_via_annular_width": 0.13, "min_via_diameter": 0.6,
         "solder_mask_to_copper_clearance": 0.0, "use_height_for_length_calcs": True}
CLASSES = [{"name": "Default", "clearance": 0.2, "track_width": 0.25, "via_diameter": 0.6, "via_drill": 0.3},
           {"name": "power", "clearance": 0.2, "track_width": 0.4, "via_diameter": 0.6, "via_drill": 0.3},
           {"name": "bus", "clearance": 0.25, "track_width": 0.3, "via_diameter": 0.6, "via_drill": 0.3}]
PATTERNS = [("power", "GND"), ("power", "+3V3"), ("bus", "CAN?"), ("bus", "TERM")]
