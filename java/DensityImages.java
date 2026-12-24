import java.awt.Graphics2D;
import java.awt.RenderingHints;
import java.awt.color.ColorSpace;
import java.awt.image.BufferedImage;
import java.awt.image.Raster;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.Map;
import javax.imageio.IIOImage;
import javax.imageio.ImageIO;
import javax.imageio.ImageReader;
import javax.imageio.ImageWriteParam;
import javax.imageio.ImageWriter;
import javax.imageio.stream.ImageInputStream;
import javax.imageio.stream.ImageOutputStream;

/**
 * Writes a PNG or JPEG into the drawable-* folder of each screen density. The original is copied as
 * xxxhdpi, four pixels per dp, and scaled down for the others. Prints the size in dp.
 *
 * <p>Usage: DensityImages image res-folder file-name
 */
public class DensityImages {
    public static void main(String[] args) {
        try {
            run(new File(args[0]), Paths.get(args[1]), args[2]);
        } catch (Exception e) {
            System.err.print(e.getMessage() != null ? e.getMessage() : e.toString());
            System.exit(1);
        }
    }

    private static void run(File source, Path res, String name) throws Exception {
        try (ImageInputStream in = ImageIO.createImageInputStream(source)) {
            var readers = ImageIO.getImageReaders(in);
            if (!readers.hasNext()) {
                throw new Exception("not a PNG or JPEG image");
            }
            ImageReader reader = readers.next();
            String format = reader.getFormatName().toLowerCase();
            if (!format.equals("png") && !format.equals("jpeg")) {
                throw new Exception("the file is a " + format + ", whatever its extension says");
            }
            reader.setInput(in);
            BufferedImage image = ungrey(reader.read(0));
            byte[] original = Files.readAllBytes(source.toPath());
            int w = image.getWidth();
            int h = image.getHeight();
            byte[] exif = format.equals("jpeg") ? exif(original) : null;

            // No step scales below half, where bilinear filtering starts to skip pixels.
            BufferedImage xxhdpi = scale(image, w, h, 0.75);
            BufferedImage xhdpi = scale(image, w, h, 0.5);
            Map<String, byte[]> files = new LinkedHashMap<>();
            files.put("mdpi", encode(scale(xhdpi, w, h, 0.25), format, exif));
            files.put("hdpi", encode(scale(xxhdpi, w, h, 0.375), format, exif));
            files.put("xhdpi", encode(xhdpi, format, exif));
            files.put("xxhdpi", encode(xxhdpi, format, exif));
            files.put("xxxhdpi", original);
            // Only now that every size is ready, so a bad image leaves nothing behind.
            for (Map.Entry<String, byte[]> file : files.entrySet()) {
                Path dir = Files.createDirectories(res.resolve("drawable-" + file.getKey()));
                Files.write(dir.resolve(name), file.getValue());
            }
            System.out.print(size(w, 0.25) + "x" + size(h, 0.25));
        }
    }

    private static int size(int original, double factor) {
        return Math.max(1, (int) Math.round(original * factor));
    }

    private static BufferedImage scale(BufferedImage from, int w, int h, double factor) {
        boolean alpha = from.getColorModel().hasAlpha();
        // Premultiplied, so transparent pixels do not bleed their color into the edges.
        int type = alpha ? BufferedImage.TYPE_INT_ARGB_PRE : BufferedImage.TYPE_INT_RGB;
        BufferedImage to = new BufferedImage(size(w, factor), size(h, factor), type);
        Graphics2D g = to.createGraphics();
        g.setRenderingHint(
                RenderingHints.KEY_INTERPOLATION, RenderingHints.VALUE_INTERPOLATION_BILINEAR);
        g.drawImage(from, 0, 0, to.getWidth(), to.getHeight(), null);
        g.dispose();
        return to;
    }

    private static byte[] encode(BufferedImage image, String format, byte[] exif)
            throws Exception {
        if (image.getColorModel().hasAlpha()) {
            BufferedImage plain =
                    new BufferedImage(
                            image.getWidth(), image.getHeight(), BufferedImage.TYPE_INT_ARGB);
            Graphics2D g = plain.createGraphics();
            g.drawImage(image, 0, 0, null);
            g.dispose();
            image = plain;
        }
        ImageWriter writer = ImageIO.getImageWritersByFormatName(format).next();
        ImageWriteParam param = writer.getDefaultWriteParam();
        if (format.equals("jpeg")) {
            param.setCompressionMode(ImageWriteParam.MODE_EXPLICIT);
            param.setCompressionQuality(0.92f);
        }
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        try (ImageOutputStream out = ImageIO.createImageOutputStream(bytes)) {
            writer.setOutput(out);
            writer.write(null, new IIOImage(image, null, null), param);
        }
        writer.dispose();
        if (exif == null) {
            return bytes.toByteArray();
        }
        // After the JFIF segment, which has to come first.
        byte[] jpeg = bytes.toByteArray();
        int at = segmentEnd(jpeg, 2);
        bytes.reset();
        bytes.write(jpeg, 0, at);
        bytes.write(exif, 0, exif.length);
        bytes.write(jpeg, at, jpeg.length - at);
        return bytes.toByteArray();
    }

    /**
     * The EXIF segment of a JPEG, which says how a camera photo is rotated, or null. Read by hand,
     * because ImageIO rejects the metadata of some cameras.
     */
    private static byte[] exif(byte[] jpeg) {
        int at = 2;
        while (at + 10 <= jpeg.length && (jpeg[at] & 0xff) == 0xff && (jpeg[at + 1] & 0xff) != 0xda) {
            int end = segmentEnd(jpeg, at);
            boolean isExif = new String(jpeg, at + 4, 4, StandardCharsets.ISO_8859_1).equals("Exif");
            if ((jpeg[at + 1] & 0xff) == 0xe1 && isExif && end <= jpeg.length) {
                return Arrays.copyOfRange(jpeg, at, end);
            }
            at = end;
        }
        return null;
    }

    private static int segmentEnd(byte[] jpeg, int at) {
        return at + 2 + ((jpeg[at + 2] & 0xff) << 8 | jpeg[at + 3] & 0xff);
    }

    /**
     * Grey pixels as RGB with the same values. Java2D takes grey with alpha for linear light and
     * would brighten it.
     */
    private static BufferedImage ungrey(BufferedImage image) {
        if (image.getColorModel().getColorSpace().getType() != ColorSpace.TYPE_GRAY) {
            return image;
        }
        Raster raster = image.getRaster();
        boolean alpha = raster.getNumBands() == 2;
        int shift = raster.getSampleModel().getSampleSize(0) - 8;
        int type = alpha ? BufferedImage.TYPE_INT_ARGB : BufferedImage.TYPE_INT_RGB;
        BufferedImage rgb = new BufferedImage(image.getWidth(), image.getHeight(), type);
        for (int y = 0; y < image.getHeight(); y++) {
            for (int x = 0; x < image.getWidth(); x++) {
                int grey = raster.getSample(x, y, 0) >> shift;
                int opacity = alpha ? raster.getSample(x, y, 1) >> shift : 0xff;
                rgb.setRGB(x, y, opacity << 24 | grey << 16 | grey << 8 | grey);
            }
        }
        return rgb;
    }
}
