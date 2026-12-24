package dev.leo.touchlab;

import java.net.InetAddress;
import java.net.Inet6Address;
import java.util.Arrays;
import java.util.Collections;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/** Local, synthetic credentials and a tiny disposable process. No device, DNS or control plane. */
public final class MeshSessionTest implements MeshSession.Listener {
    private static final String PAIR="00112233445566778899aabbccddeeff";
    private static final String KEY="sample_key-123456";
    private static final String INVITE="TL2|relay|30001|192.168.9.2|10.0.0.8|"+KEY+"|"+PAIR;
    private static final String PIN=PAIR+PAIR;
    private static final String WAN="TL3|wan-auto|443|1.2.3.4|"+PIN+"|"+KEY+"|"+PAIR;
    private static final String HOST="lab-9.pinggy-free.link";
    private static final String RELAY="TL4|wan-relay|443|1.2.3.4|"+PIN+"|"+KEY+"|"+HOST+"|"+PAIR;
    private static final String RELAY_COMMAND="pad wan-relay 443 1.2.3.4 "+PIN+" "+KEY+" "+HOST;
    private static final String AUTO=RELAY.replace("wan-relay","wan-auto");
    private static final String AUTO_COMMAND=RELAY_COMMAND.replace("wan-relay","wan-auto");
    private static final String SELF_HOSTED=AUTO.replace(HOST,"ip");
    private static final String UDP=AUTO.replace(HOST,"udp");
    private static final String UDP_COMMAND=AUTO_COMMAND.replace(HOST,"udp");
    private final LinkedBlockingQueue<String> events=new LinkedBlockingQueue<>();

    public void waiting() { events.add("up"); }
    public void ready(String local,int video) {
        events.add(("TL1|127.0.0.1|33001|"+PAIR).equals(local) && video==33002 ? "ready" : "bad port");
    }
    public void failed(String reason) {
        events.add(reason.contains(KEY) || reason.contains(PAIR) ? "leaked" : "failed");
    }

    private static void format() {
        assert !new MeshSession.Code(INVITE).relay443;
        new MeshSession.Code(INVITE.replace("relay","direct"));
        assert MeshSession.isMeshCode(WAN) && MeshSession.isMeshCode(INVITE);
        assert !MeshSession.isMeshCode(null) && !MeshSession.isMeshCode("TL1|") && !MeshSession.isMeshCode("TL30|");
        for (String mode : new String[]{"wan-auto","wan-direct","wan-relay"}) {
            MeshSession.Code code=new MeshSession.Code(WAN.replace("wan-auto",mode));
            assert !code.relay443 && !code.auto443;
            assert code.confirmation.contains("1.2.3.4:443");
            assert !code.confirmation.contains(KEY) && !code.confirmation.contains(PAIR);
        }
        for (String good : new String[]{"10.1.2.3","172.16.2.3","192.168.0.3","100.63.255.255",
                "100.128.0.1","192.0.1.3","223.0.0.1","198.20.2.3","169.253.1.1"})
            new MeshSession.Code(WAN.replace("1.2.3.4",good));
        for (String bad : new String[]{"127.0.0.1","0.0.0.0","0.1.2.3","127.255.255.254","169.254.20.1",
                "224.0.0.1","239.255.1.1","240.1.2.3","255.255.255.255","198.18.0.7","198.19.255.254",
                "100.64.0.0","100.127.255.255","192.0.0.1","192.0.2.2","198.51.100.3","203.0.113.4",
                "192.168.01.8","1.2.3","::1","12.3.4.256","example.test","1.2.3.4:443","1.2.3.4\nSTOP"})
            invalid(WAN.replace("1.2.3.4",bad));
        for (String bad : new String[]{WAN.replace("TL3","TL2"), WAN.replace("wan-auto","relay"),
                WAN.replace("wan-auto","auto"), WAN.replace("wan-auto","wan-other"),
                WAN.replace("443","0"), WAN.replace("443","65536"), WAN.replace("443","0443"),
                WAN.replace(PIN,PIN.toUpperCase()), WAN.replace(PIN,PIN.substring(1)), WAN.replace(PIN,PIN+"0"),
                WAN.replace(PIN,"1.2.3.4"), WAN.replace(PIN,"g"+PIN.substring(1)), WAN.replace(KEY,""),
                WAN.replace(KEY,KEY+"\nSTOP"), WAN+"|", WAN+"1", INVITE.replace("TL2","TL3")}) invalid(bad);
        for (String good : new String[]{"172.16.0.1","172.31.255.254","10.255.255.254","192.168.0.9"})
            assert MeshSession.privateAddress(good);
        for (String bad : new String[]{"172.15.9.9","172.32.9.9","0.0.0.0","127.0.0.1","192.168.00.1",
                "192.168.1.256","8.8.8.8","100.65.0.1","::1","localhost","10.1.2","10.0.0.1 "}) {
            invalid(INVITE.replace("10.0.0.8",bad));
            invalid(INVITE.replace("192.168.9.2",bad));
        }
        for (String bad : new String[]{INVITE+"|", INVITE.replace("relay","auto"), INVITE.replace("30001","0"),
                INVITE.replace("30001","01"), INVITE.replace("10.0.0.8","192.168.9.2"),
                INVITE.replace("30001","65536"), INVITE.replace(KEY,"short"), INVITE.replace(KEY,KEY+"\nSTOP"),
                INVITE.replace(KEY,KEY+" a"), INVITE.replace(PAIR,PAIR+"1"), INVITE.replace(PAIR,"")}) invalid(bad);
        assert new MeshSession.Code(UDP).routeProgress.contains("尝试 P2P 直连");
        assert !new MeshSession.Code(RELAY).routeProgress.contains("直连");
        assert !new MeshSession.Code(WAN.replace("wan-auto","wan-direct")).routeProgress.contains("中继");
        MeshSession.Stats stats=new MeshSession.Stats();
        assert new MeshSession.Stats(true,true).receivedRoute().equals("最近收包 · 待确认");
        for (String row : new String[]{"STATS 99 0 0 直连","STATS 99 25 0 中继","STATS 99 25 0 中继",
                "STATS 99 25 12 其他","STATS 100 32 12 混合"}) {
            String[] fields=row.split(" ");
            stats=new MeshSession.Stats(stats,fields);
            assert fields[4].equals(stats.route);
            assert stats.receivedRoute().equals("最近收包 · "+("直连".equals(fields[4]) ? "P2P 直连" : fields[4]));
        }
        assert stats.line().equals("PAD_MESH direct=100 relay=32 other=12");
        // Only the delta of actual traffic determines the toolbar route.
        // Initial relay discovery must not pin the display to relay forever.
        stats=new MeshSession.Stats();
        assert stats.route.equals("待确认");
        for (String row : new String[]{"STATS 0 0 0 待确认","STATS 0 90 0 中继","STATS 90 90 0 直连",
                "STATS 90 90 0 直连","STATS 90 200 0 中继","STATS 210 201 0 混合","STATS 330 201 0 直连"}) {
            String[] fields=row.split(" ");
            stats=new MeshSession.Stats(stats,fields);
            assert fields[4].equals(stats.route);
        }
        assert stats.line().equals("PAD_MESH direct=330 relay=201 other=0");
    }
    private static void relayFormat() {
        assert MeshSession.isRemoteCode(RELAY) && MeshSession.isMeshCode(RELAY);
        assert MeshSession.isRemoteCode(WAN) && !MeshSession.isRemoteCode(INVITE);
        assert !MeshSession.isRemoteCode(null) && !MeshSession.isMeshCode("TL40|");
        String longestLabel=new String(new char[63]).replace('\0','x');
        String longestHost=longestLabel+"."+longestLabel.substring(0,52)+".pinggy.io";
        assert longestHost.length()==126;
        for (String valid : new String[]{HOST,"a.pinggy.link","5.lab-0.pinggy.io",longestHost}) {
            for (String invitation : new String[]{AUTO,RELAY}) {
                MeshSession.Code code=new MeshSession.Code(invitation.replace(HOST,valid));
                boolean auto=invitation.equals(AUTO);
                assert code.relay443 && code.auto443==auto;
                assert code.startupSeconds()==(auto ? 65 : 45);
                assert code.confirmation.contains(valid) && code.confirmation.contains("1.2.3.4:443");
                assert code.confirmation.contains("Cloudflare STUN")==auto;
                assert code.confirmation.contains("优先直连")==auto;
                assert code.confirmation.contains("直连失败时使用中继")==auto;
                assert !code.confirmation.contains(KEY) && !code.confirmation.contains(PAIR);
            }
        }
        for (String invalid : new String[]{"", "pinggy.link","pinggy.io","pinggy-free.link",".pinggy.link",
                "X.pinggy.io","bad_p.pinggy.link","-a.pinggy.link","x-.pinggy.io","a..pinggy.link",
                "notpinggy.io","a.pinggy.io.attacker.test","a.pinggy.io.","a.pinggy.io:443",
                "a.pinggy.io/","b@a.pinggy.io","1 a.pinggy.io","x\ny.pinggy.link","中文.pinggy.link",
                "x"+longestLabel+".pinggy.link", longestHost.replace(".pinggy.io","x.pinggy.io")})
            for (String invitation : new String[]{AUTO,RELAY}) invalid(invitation.replace(HOST,invalid));
        for (String invalid : new String[]{RELAY.replace("wan-relay","wan-direct"),RELAY.replace("wan-relay","auto"),
                RELAY.replace("wan-relay","wan-auto "),RELAY.replace("wan-relay","wan-other"),
                RELAY.replace("443","8443"),RELAY.replace("443","0443"),RELAY.replace("1.2.3.4","127.0.0.1"),
                RELAY.replace("TL4","TL3"),RELAY.replace("TL4","TL2"),RELAY.replace(PIN,PIN.toUpperCase()),
                RELAY.replace(KEY,"short"),RELAY.replace(HOST+"|",""),WAN.replace("TL3","TL4"),
                RELAY+"1",RELAY+"|",RELAY+"\nSTOP"}) {
            invalid(invalid);
            invalid(invalid.replace("wan-relay","wan-auto"));
        }
    }

    private static void invalid(String value) {
        try { new MeshSession.Code(value); throw new AssertionError("accepted malformed mesh invitation"); }
        catch (IllegalArgumentException expected) {}
    }

    private static void selfHostedFormat(String invitation) {
        boolean udp=invitation.equals(UDP);
        for (String port : new String[]{"443","1024","8443","65535"}) {
            MeshSession.Code code=new MeshSession.Code(invitation.replace("|443|","|"+port+"|"));
            assert code.selfHosted && code.auto443 && code.relay443 && code.startupSeconds()==65;
            assert code.udp==udp && code.confirmation.contains("优先 UDP")==udp;
            assert code.confirmation.contains("1.2.3.4:"+port) && code.confirmation.contains("自管中继");
            assert !code.confirmation.contains("中继域名") && code.confirmation.contains("Cloudflare STUN");
            assert !code.confirmation.contains(KEY) && !code.confirmation.contains(PAIR);
        }
        for (String addr : new String[]{"10.0.0.1","172.16.0.1","172.31.255.254","192.168.1.3",
                "127.0.0.1","100.64.0.1","169.254.1.9","198.51.100.1","224.0.0.1","1.02.3.4","::1"})
            invalid(invitation.replace("1.2.3.4",addr));
        for (String port : new String[]{"0","22","80","442","444","1023","65536","0443","+443"})
            invalid(invitation.replace("|443|","|"+port+"|"));
        for (String marker : new String[]{"IP","Ip","ip.","ip:443","ip extra","1.2.3.4","UDP","udp ","udp:443"})
            invalid(invitation.replace(udp ? "|udp|" : "|ip|","|"+marker+"|"));
        for (String mode : new String[]{"wan-relay","wan-direct","relay","direct"})
            invalid(invitation.replace("wan-auto",mode));
        invalid(invitation.replace(PIN,PIN.toUpperCase()));
    }

    private void process(String response,boolean success) throws Exception {
        process(INVITE,"pad relay 30001 192.168.9.2 10.0.0.8 "+KEY,response,success);
    }

    private String process(String invitation,String expected,String response,boolean success) throws Exception {
        return process(invitation,expected,response,success,true);
    }
    private String process(String invitation,String expected,String response,boolean success,boolean up) throws Exception {
        return process(invitation,expected,response,success,up,Diagnostics.NONE);
    }
    private enum Diagnostics { NONE, ROUTE, P2P }

    private String process(String invitation,String expected,String response,boolean success,boolean up,Diagnostics diagnostics) throws Exception {
        boolean udp=UDP.equals(invitation);
        boolean routes=diagnostics!=Diagnostics.NONE, p2p=diagnostics==Diagnostics.P2P;
        Path dir=Files.createTempDirectory("touchlab-mesh-test");
        Path helper=dir.resolve("helper"), stop=dir.resolve("stop");
        String script="#!/bin/sh\nset -eu\n[ \"$#\" = 0 ] && [ \"$HOME\" = \"$TMPDIR\" ] || exit 3\n"
                +(udp ? "[ \"$TOUCHLAB_ROUTE_STATS\" = 1 ] && [ \"$TOUCHLAB_PROBE_STATS\" = 1 ]"
                        +" && [ \"$TOUCHLAB_P2P_STATS\" = 1 ] || exit 5\n"
                      : "[ -z \"${TOUCHLAB_ROUTE_STATS:-}${TOUCHLAB_P2P_STATS:-}\" ] || exit 5\n")
                +"IFS= read -r command\n"
                +"[ \"$command\" = '"+expected+"' ] || exit 4\n"
                +(up ? "echo UP\n" : "")
                +(up && !udp ? "echo 'STATS 4 11 0'\n" : "")
                +"echo '"+response+"'\nread -r line\n"
                +"[ \"$line\" = STOP ] && touch ../stop\n"
                +(routes ? "echo 'STATS 4 14 0'\necho 'UDPSTATS 14 0 1 1 0 0 0 1 0'\necho 'ROUTE 0 0 4 0 0 0'\n" : "")
                +(p2p ? "echo 'P2P 2 3 7 5 3 2'\n" : "")
                +(success ? "echo 'STATS 4 15 0'\n" : "")
                +(success && udp ? "echo 'UDPSTATS 14 1 0'\n" : "")
                +(routes ? "echo 'ROUTE 0 0 5 0 0 0'\n" : "")
                +(p2p ? "echo 'P2P 1 1 8 6 2 1'\n" : "");
        Files.write(helper,script.getBytes(StandardCharsets.US_ASCII));
        assert helper.toFile().setExecutable(true);
        MeshSession mesh=new MeshSession(this);
        try {
            mesh.start(helper.toFile(),dir.toFile(),new MeshSession.Code(invitation));
            if (up) assert "up".equals(events.poll(3,TimeUnit.SECONDS));
            if (!success && response.contains("\nREADY 33001 33002\n"))
                assert "ready".equals(events.poll(3,TimeUnit.SECONDS));
            assert (success ? "ready" : "failed").equals(events.poll(3,TimeUnit.SECONDS));
            if (success && response.startsWith("DISCOVERY ")) {
                String[] bits=response.split("\n")[0].split(" ");
                assert mesh.discovery().equals("PAD_DISCOVERY stun="+bits[1]+" public="+bits[2]);
                assert mesh.stats().route.equals(udp ? "待确认" : "混合");
                assert mesh.fastVideo()==response.contains("UDP 1");
            } else if (success || (!udp && !invitation.equals(AUTO))) assert mesh.discovery().isEmpty();
            if (!udp) assert mesh.stats().line().equals(up ? "PAD_MESH direct=4 relay=11 other=0" : "PAD_MESH direct=0 relay=0 other=0");
            if (success) { mesh.close(); mesh.close(); }
            assert mesh.awaitClosed(3000) && Files.exists(stop) && events.isEmpty();
            assert mesh.failure().isEmpty()==success && !mesh.failure().contains(KEY) && !mesh.failure().contains(PAIR);
            String report=mesh.pairingStats();
            assert report.contains("毫秒") && report.contains(success ? "等待配对确认" : "配对提示");
            if (!up) assert report.contains("等待私网就绪") && !report.contains("已接入私网");
            String policy=udp || invitation.contains("|ip|") ? "自管中继自动选路" :
                    invitation.equals(AUTO) ? "443 自动选路" : invitation.startsWith("TL4|") ? "443 中继" : "私网";
            assert report.startsWith(policy) && mesh.policy().equals(policy);
            for (String secret : new String[]{KEY,PAIR,HOST,"1.2.3.4","192.168.9.2","33001"})
                assert !report.contains(secret);
            if (success) {
                assert mesh.stats().line().equals("PAD_MESH direct=4 relay=15 other=0"
                        +(udp ? "\nPAD_UDP udp=14 tcp=1 fast=0" : ""));
                if (routes) {
                    assert mesh.discovery().equals("PAD_DISCOVERY stun=1 public=1\nPAD_ROUTE 0 0 5 0 0 0"
                            +(p2p ? "\nPAD_P2P 1 1 8 6 2 1" : ""));
                    assert mesh.stats().route.equals("TCP 中继");
                } else assert !mesh.discovery().contains("PAD_ROUTE") && !mesh.discovery().contains("PAD_P2P");
                assert !mesh.fastVideo();
            }
            return mesh.failure();
        } finally {
            mesh.close();
            mesh.awaitClosed(3000);
            Files.deleteIfExists(helper);
            Files.deleteIfExists(stop);
            Files.deleteIfExists(dir);
        }
    }

    private static void routeStats() {
        MeshSession.RouteStats first=new MeshSession.RouteStats(null,"ROUTE 0 0 5 0 0 0".split(" "));
        MeshSession.RouteStats next=new MeshSession.RouteStats(first,"ROUTE 1 2 5 3 4 999999999999".split(" "));
        assert next.line.equals("PAD_ROUTE 1 2 5 3 4 999999999999");
        for (String row : new String[]{"ROUTE 1 2 3 4 5", "ROUTE 1 2 3 4 5 6 7", "ROUTE 0  0 0 0 0",
                "ROUTE 0 0 0 0 0 0 ", "ROUTE -1 0 0 0 0 0", "ROUTE 0 +1 0 0 0 0",
                "ROUTE 0 0 00 0 0 0", "ROUTE 0 0 0 01 0 0", "ROUTE 0 0 0 0 １ 0",
                "ROUTE 0 0 0 0 0 1000000000000", "ROUTE 0 0 0 0 0 "+KEY}) {
            try {
                new MeshSession.RouteStats(null,row.split(" ",-1));
                throw new AssertionError("accepted invalid route counters");
            } catch (IllegalArgumentException expected) {}
        }
        for (int i=1;i<=6;i++) {
            String[] values="ROUTE 1 2 5 3 4 999999999999".split(" ");
            values[i]="0";
            try {
                new MeshSession.RouteStats(next,values);
                throw new AssertionError("accepted decreasing route counter");
            } catch (IllegalArgumentException expected) {}
        }
    }
    private static void p2pStats() {
        MeshSession.P2PStats first=new MeshSession.P2PStats(null,"P2P 3 2 5 4 2 2".split(" "));
        MeshSession.P2PStats next=new MeshSession.P2PStats(first,"P2P 0 0 999999999999 4 0 0".split(" "));
        assert next.line.equals("PAD_P2P 0 0 999999999999 4 0 0");
        for (String row : new String[]{"ROUTE 0 0 5 4 2 1","P2P 0 0 5 4 2","P2P 0 0 5 4 2 1 0",
                "P2P 0 0 4 4 2 1","P2P 0 0 5 3 2 1","P2P 0 0 5 4 2 3","P2P 0 0 5 4 2 00",
                "P2P  0 5 4 2 1","P2P 0 -1 5 4 2 1","P2P 0 0 1000000000000 4 2 1",
                "P2P 0 0 5 4 1.2.3.4 1","P2P "+KEY+" 0 5 4 2 1"}) {
            try {
                new MeshSession.P2PStats(first,row.split(" ",-1));
                throw new AssertionError("accepted invalid P2P statistics");
            } catch (IllegalArgumentException expected) {}
        }
    }
    private static void udpStats() {
        for (boolean initial : new boolean[]{false,true}) {
            MeshSession.Stats s=new MeshSession.Stats(true,initial);
            assert s.route.equals("待确认") && s.fast==initial;
            String[] paths={"UDP 中继","TCP 中继","直连","直连","UDP/TCP 中继","混合"};
            int i=0;
            for (String sample : new String[]{"0 16 16 0 1","0 20 16 4 0","5 20 16 4 1",
                    "5 20 16 4 0","5 24 17 7 0","6 26 18 8 1"}) {
                String[] f=sample.split(" ");
                s=new MeshSession.Stats(s,new String[]{"STATS",f[0],f[1],"0"},
                        new String[]{"UDPSTATS",f[2],f[3],f[4]});
                assert s.route.equals(paths[i++]) && s.fast=="1".equals(f[4]);
                assert s.receivedRoute().contains("P2P") == "直连".equals(s.route);
            }
            assert s.line().equals("PAD_MESH direct=6 relay=26 other=0\nPAD_UDP udp=18 tcp=8 fast=1");
            for (String row : new String[]{"18 9 1","17 11 1","21 7 1","20 8 01","20 8 2","20 8 -1",
                    "20 +8 0","20 -8 0","20 8x 0","20 08 0","020 8 0","9223372036854775808 8 0"}) {
                try {
                    new MeshSession.Stats(s,"STATS 6 28 0".split(" "),("UDPSTATS "+row).split(" "));
                    throw new AssertionError("accepted invalid UDP sample");
                } catch (IllegalArgumentException expected) {}
            }
        }
    }

    private static void localCandidates() throws Exception {
        InetAddress local=InetAddress.getByAddress(new byte[]{10,0,0,2});
        InetAddress ula=InetAddress.getByName("fd00::1");
        InetAddress link=InetAddress.getByName("fe80::1");
        InetAddress global=InetAddress.getByName("2400::2");
        InetAddress scoped=Inet6Address.getByAddress(null,global.getAddress(),6);
        assert MeshSession.sameLink(local,Collections.enumeration(Arrays.asList(local,ula,link)))==null;
        assert MeshSession.sameLink(link,Collections.enumeration(Arrays.asList(global)))==null;
        assert ("10.0.0.2,"+global.getHostAddress()).equals(MeshSession.sameLink(local,
                Collections.enumeration(Arrays.asList(local,link,ula,scoped))));
    }

    public static void main(String[] args) throws Exception {
        localCandidates();
        format();
        relayFormat();
        selfHostedFormat(SELF_HOSTED);
        selfHostedFormat(UDP);
        udpStats();
        routeStats();
        p2pStats();
        String discovery="DISCOVERY 1 1\n", ready="READY 33001 33002";
        for (Diagnostics mode:new Diagnostics[]{Diagnostics.ROUTE,Diagnostics.P2P})
            new MeshSessionTest().process(UDP,UDP_COMMAND,discovery+"UDP 1\n"+ready,true,true,mode);
        String pair="STATS 4 14 0\nUDPSTATS 14 0 1\n", route="ROUTE 0 0 0 0 0 0\n", p2p="P2P 0 0 0 0 0 0";
        for (String bad:new String[]{p2p,pair+p2p,pair+route+p2p+"\n"+p2p,pair+route+"P2P 0 0 0 0 0 "+KEY})
            new MeshSessionTest().process(UDP,UDP_COMMAND,discovery+"UDP 1\n"+ready+"\n"+bad,false);
        for (String value:new String[]{"1","0"})
            new MeshSessionTest().process(UDP,UDP_COMMAND,discovery+"UDP "+value+"\n"+ready,true);
        for (String bad:new String[]{"UDP 1\n",discovery,discovery+"UDP 1\nUDP 0\n",
                discovery+"UDP 01\n",discovery+"UDP 2\n",discovery+"UDP 1 extra\n",
                discovery+"UDP 1\nUDPSTATS 0 0 1\n",discovery+"STATS 0 0 0\nUDP 1\n",
                discovery+"UDP 1\nROUTE 0 0 0 0 0 0\n"})
            new MeshSessionTest().process(UDP,UDP_COMMAND,bad+ready,false);
        new MeshSessionTest().process(AUTO,AUTO_COMMAND,discovery+"UDP 1\n"+ready,false);
        new MeshSessionTest().process(SELF_HOSTED.replace("|443|","|8443|"),
                AUTO_COMMAND.replace(HOST,"ip").replace(" 443 "," 8443 "),"DISCOVERY 1 1\nREADY 33001 33002",true);
        new MeshSessionTest().process(RELAY,RELAY_COMMAND,"READY 33001 33002",true);
        new MeshSessionTest().process(AUTO,AUTO_COMMAND,"READY 33001 33002",true);
        for (String bits : new String[]{"0 0","1 0","1 1"})
            new MeshSessionTest().process(AUTO,AUTO_COMMAND,"DISCOVERY "+bits+"\nREADY 33001 33002",true);
        for (String bad : new String[]{"0 1","1","1 2","-1 0","1 00","1 1 extra","1 1.2.3.4","1 "+KEY,
                "1 0\nDISCOVERY 1 1"})
            new MeshSessionTest().process(AUTO,AUTO_COMMAND,"DISCOVERY "+bad+"\nREADY 33001 33002",false);
        new MeshSessionTest().process(AUTO,AUTO_COMMAND,"DISCOVERY 1 0\nREADY 33001 33002",false,false);
        new MeshSessionTest().process(RELAY,RELAY_COMMAND,"DISCOVERY 1 1\nREADY 33001 33002",false);
        new MeshSessionTest().process(AUTO,AUTO_COMMAND,"ERROR topology",false,false);
        new MeshSessionTest().process(AUTO,AUTO_COMMAND,"ERROR "+KEY,false,false);
        for (String[] error : new String[][]{{"unreachable","无法连接配对服务器"},{"tls","TLS"},
                {"control","尚未确认私网就绪"},{"handshaketimeout","握手超时"},
                {"relaypending","已取得私网地址"},{"topology","中继信息校验失败"}}) {
            String message=new MeshSessionTest().process(RELAY,RELAY_COMMAND,"ERROR "+error[0],false,
                    error[0].equals("handshaketimeout"));
            assert message.contains(error[1]) && !message.contains(HOST) && !message.contains("1.2.3.4");
        }
        for (String bad : new String[]{"READY 1111 1111","READY 0 3333","READY 5555 65536",
                "ERROR nopeer","ERROR "+KEY,"STATS 1 -2 0","STATS 4 10 0",
                "STATS 4 9223372036854775808 0"}) new MeshSessionTest().process(bad,false);
        new MeshSessionTest().process("READY 33001 33002",true);
        for (String mode : new String[]{"wan-auto","wan-direct","wan-relay"})
            new MeshSessionTest().process(WAN.replace("wan-auto",mode),
                    "pad "+mode+" 443 1.2.3.4 "+PIN+" "+KEY,"READY 33001 33002",true);
        System.out.println("PASS   TL2/TL3/TL4 配对码、443 直连优先与固定中继、STUN 提示、地址与指纹、UDP/TCP 动态路由统计、错误脱敏与进程清理");
    }
}
