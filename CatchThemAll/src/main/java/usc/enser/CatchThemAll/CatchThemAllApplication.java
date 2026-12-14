package usc.enser.CatchThemAll;

import com.example.grpc.CaptureServiceGrpc;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.grpc.client.ImportGrpcClients;

@SpringBootApplication
@ImportGrpcClients(
    // Canal nombrado: `target` referencia el canal `user-service` definido en
    // application.properties (`spring.grpc.client.channel.user-service.target`).
    // Si el canal no existe, Spring interpreta este texto como dirección y
    // falla al resolver el host "user-service".
    target = "user-service",
    types = CaptureServiceGrpc.CaptureServiceFutureStub.class
)
public class CatchThemAllApplication {

	public static void main(String[] args) {
		SpringApplication.run(CatchThemAllApplication.class, args);
	}

}
