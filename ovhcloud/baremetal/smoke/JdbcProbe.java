// Single-file JDBC probe: java -cp flight-sql-jdbc-driver.jar JdbcProbe.java
// Env: JDBC_URL, USER, PASSWORD. Prints the nation count.
import java.sql.*;
import java.util.Properties;

public class JdbcProbe {
  public static void main(String[] a) throws Exception {
    Properties p = new Properties();
    p.setProperty("user", System.getenv("USER"));
    p.setProperty("password", System.getenv("PASSWORD"));
    try (Connection c = DriverManager.getConnection(System.getenv("JDBC_URL"), p);
         Statement s = c.createStatement();
         ResultSet r = s.executeQuery("SELECT count(*) FROM tpch1.nation")) {
      r.next();
      System.out.println(r.getLong(1));
    }
  }
}
