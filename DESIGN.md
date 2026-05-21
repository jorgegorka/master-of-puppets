# Design

## North Star

The Master of Puppets Web homepage should feel like a precision software atelier: part engineering bench, part material study, part finished product surface. The attached design preview is the reference point: a split black and porcelain specimen board with exact geometry, etched symbols, measured routing lines, brushed metal, dark composite, deep burgundy lacquer, and one controlled cyan signal.

This is not a generic agency landing page. It should feel assembled, machined, and intentionally quiet. The visitor should understand that the company builds serious systems from proven components, then custom-fits them with care.

## Visual Voice

- Technical, but not developer-costume technical.
- Premium, but not luxury editorial.
- Precise, but still approachable for business buyers.
- Product-led, not portfolio-led.
- Quietly cinematic, never decorative for its own sake.

Use the image as a physical object reference: instrument panel, architectural sample board, manufacturing blueprint, and software system map.

## Palette

Use OKLCH for new CSS where practical. Avoid pure black and pure white in new homepage work.

### Core Roles

| Role | OKLCH | Usage |
| --- | --- | --- |
| Carbon | `oklch(14% 0.01 245)` | Dark panels, footer-like bands, blueprint backgrounds |
| Graphite | `oklch(21% 0.012 245)` | Secondary dark surfaces, dark material swatches |
| Porcelain | `oklch(96.5% 0.012 80)` | Main light surface, calm page backgrounds |
| Paper Edge | `oklch(91% 0.012 80)` | Subtle separators, inset panels, light grid lines |
| Ink | `oklch(20% 0.012 245)` | Primary text on light surfaces |
| Smoke | `oklch(55% 0.012 245)` | Secondary copy, labels, inactive states |
| Signal Cyan | `oklch(76% 0.16 215)` | Rare active accent, focus, routing lines, one hero highlight |
| Oxide Burgundy | `oklch(29% 0.085 20)` | Deep product accent, lacquer surface, selective emphasis |
| Brushed Steel | `oklch(73% 0.008 245)` | Dividers, technical lines, material references |
| Aged Brass | `oklch(66% 0.035 78)` | Warm metal accent in small doses |

### Color Strategy

Use a restrained material palette with one live signal color. Most of the surface should be carbon, porcelain, and steel. Cyan should appear like a powered circuit: valuable because it is rare. Burgundy and brass add physical warmth, but should never dominate.

Avoid:

- Purple-blue SaaS gradients.
- Beige editorial pages.
- Bright multicolor product-card grids.
- Cyan everywhere. One signal line is stronger than ten glowing accents.

## Typography

Use the current site direction of a clean sans family for homepage UI and marketing copy. Keep headings mechanical and measured, with strong size contrast and careful line breaks.

### Type Behavior

- Hero heading: large, low line-height, confident weight, tight but readable.
- Section headings: compact, left-aligned unless the section truly needs centered balance.
- Body copy: 65 to 75 characters max, generous line-height.
- Labels: short uppercase labels are allowed, but do not repeat tiny tracked kickers above every section by default.
- Numerals: use tabular numbers for stats and index labels.

Avoid display serif, italic editorial treatments, fake terminal mono styling, and gradient text. The image reference is engineered material, not magazine typography.

## Layout

The visual structure should borrow from the preview:

- Split compositions: dark and light panels can meet on a hard vertical edge.
- Measured grids: visible thin rules, coordinate marks, and alignment lines are appropriate when they carry structure.
- Material bands: sections can behave like swatches or panels instead of floating cards.
- Asymmetric placement: hero copy can occupy one side while the visual system occupies the other.
- Long horizontal lines: use them as routing paths, section separators, or product pathways.
- Hard corners by default. Use 0 to 8px radius only when needed for physical realism or image clipping.

Cards are not the default. Use cards only for distinct repeated items that need comparison. Do not put cards inside cards.

## Hero Direction

The homepage hero should be image-led or object-led, not an abstract text stack. It should echo the reference preview with:

- A dark technical half and a porcelain technical half.
- A visible material or system panel.
- Routing lines, etching, or blueprint geometry.
- One cyan signal that suggests operational intelligence or AI without becoming a neon tech trope.

The first viewport must make the brand feel physical and designed. The next section should be hinted below the fold on common desktop and mobile heights.

## Imagery And Motifs

Preferred motifs:

- Etched symbolic alphabets.
- Blueprint paths.
- Metal, lacquer, carbon, porcelain, and paper textures.
- Product screenshots treated as real artifacts, not generic SaaS previews.
- System diagrams that imply ownership, integration, and evolution.

Do not use generic office photos, smiling team stock imagery, abstract blob gradients, or fake dashboards unless they are actual product surfaces.

## Components

### Buttons

Buttons should feel like instrument controls:

- Rectangular.
- 0 to 6px radius.
- Clear border.
- Minimum 44px touch target.
- Primary action in carbon or porcelain depending on background.
- Hover can invert, shift by 1px, or reveal a thin cyan line.

### Navigation

Navigation should stay quiet and precise:

- Sticky is fine.
- Use tinted translucent surfaces only if readability remains strong.
- Avoid large pill nav treatments.
- Active and hover states should be thin, measured, and understated.

### Product Links

Product links can behave like a specimen strip or routing map:

- Numbered indexes.
- Thin dividers.
- Short product descriptors.
- Arrow or path movement on hover.

### Stats

Avoid the generic hero-metric template. Stats can appear as an instrument strip, calibration row, or proof ledger. Keep numbers subordinate to the brand story.

## Motion

Motion should feel like a calibrated device powering on:

- Slow reveal, 600ms to 900ms, ease-out-expo.
- Subtle parallax for material panels only when smooth.
- Cyan signal can trace or pulse once.
- Hover movement should be 1 to 4px.
- Respect `prefers-reduced-motion`.

Avoid bounce, elastic motion, casual floating blobs, and busy repeated animations.

## Accessibility

- Maintain WCAG AA contrast across dark and light panel transitions.
- Do not place thin light text over unpredictable image textures.
- Keep focus states visible, preferably with Signal Cyan plus a structural outline.
- Ensure Spanish and English copy fit without text overlap.
- Maintain semantic sections, headings, nav labels, and real link text.

## Implementation Notes

- Use plain Rails views, partials, and CSS in the existing asset pipeline.
- Do not add Tailwind, Bootstrap, or a frontend framework.
- Prefer editing `app/views/pages/home/*`, `config/locales/*.yml`, and `app/assets/stylesheets/07-pages/home.css` for homepage work.
- Reuse existing product screenshots and generated home assets when they fit the system.
- Use `docs/guides/styles.md` for project conventions, but let this file govern the Master of puppets Web homepage art direction.

## Anti-Patterns

- Centered hero with generic agency headline and CTA pair.
- Identical icon-card grids.
- Large rounded SaaS cards.
- Purple gradients, glass panels, gradient text, and decorative orbs.
- Monospace labels as the only signal of technical craft.
- Heavy stock-photo storytelling.
- Overexplaining the design in visible page copy.
- Making the site feel like a marketplace of products instead of a studio with a proven product base.
