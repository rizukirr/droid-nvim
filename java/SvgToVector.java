import com.android.ide.common.vectordrawable.Svg2Vector;
import java.io.ByteArrayOutputStream;
import java.nio.file.Paths;

/**
 * Prints an SVG as a vector drawable, using the converter behind Android Studio's Vector Asset
 * tool. The warnings about what it could not convert go to stderr. Run from source, with the SDK's
 * cmdline-tools on the classpath.
 */
public class SvgToVector {
    public static void main(String[] args) {
        try {
            ByteArrayOutputStream xml = new ByteArrayOutputStream();
            System.err.print(Svg2Vector.parseSvgToXml(Paths.get(args[0]), xml));
            if (xml.size() == 0) {
                System.exit(1);
            }
            System.out.write(xml.toByteArray(), 0, xml.size());
            System.out.flush();
        } catch (Exception e) {
            System.err.print(e.getMessage());
            System.exit(1);
        }
    }
}
