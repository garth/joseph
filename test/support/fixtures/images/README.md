# Image fixtures

Real images made by real encoders, so that the tests of widget pictures
check what browsers are sent, not only headers built by hand. Each is 12
by 8 pixels. They were made with ImageMagick 7, libjpeg-turbo 3.2,
libwebp 1.6 and checked with `djpeg`, `dwebp`, `webpinfo`, `gifsicle --info`
and `magick identify`:

```sh
nix-shell -p imagemagick libwebp libjpeg gifsicle
magick -size 12x8 gradient:red-blue src.png        # gradient.png
magick -size 12x8 gradient:green-yellow src2.png
magick src.png src.ppm
cjpeg -quality 80 src.ppm > photo.jpg
cjpeg -quality 80 -progressive src.ppm > progressive.jpg
cwebp -quiet -q 80 src.png -o lossy.webp
cwebp -quiet -lossless src.png -o lossless.webp
magick -size 12x8 xc:none -fill "rgba(255,0,0,0.5)" -draw "rectangle 2,2 9,5" alpha.png
cwebp -quiet -q 80 -exact alpha.png -o alpha.webp   # VP8X, ALPH and VP8
img2webp -q 80 src.png -d 100 src2.png -o animated.webp   # VP8X, ANIM and two ANMF
magick -delay 10 src.png src2.png -loop 0 animated.gif
magick src.png still.gif
```
