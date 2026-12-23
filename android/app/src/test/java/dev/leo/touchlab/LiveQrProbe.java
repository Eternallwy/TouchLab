package dev.leo.touchlab;

import com.google.zxing.*;
import com.google.zxing.common.HybridBinarizer;
import java.awt.image.BufferedImage;
import java.io.ByteArrayInputStream;
import java.nio.charset.StandardCharsets;
import javax.imageio.ImageIO;

/** Accept a loopback-only QR image via a pipe. No files, key or input events are logged. */
public final class LiveQrProbe {
    public static void main(String[] args) throws Exception {
        BufferedImage image = ImageIO.read(System.in);
        int w=image.getWidth(), h=image.getHeight();
        int[] pixels = image.getRGB(0,0,w,h,null,0,w);
        BinaryBitmap binary = new BinaryBitmap(new HybridBinarizer(new RGBLuminanceSource(w,h,pixels)));
        String decoded = new com.google.zxing.qrcode.QRCodeReader().decode(binary).getText();
        if (!decoded.startsWith("TL1|127.0.0.1|")) throw new AssertionError("仅允许回环");
        if (args.length==1 && args[0].equals("--recovery")) {
            LiveRecoveryProbe.run(decoded);
            return;
        }
        System.setIn(new ByteArrayInputStream((decoded+"\n").getBytes(StandardCharsets.US_ASCII)));
        LiveClientProbe.main(args);
    }
}
